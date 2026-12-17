// Why: each incoming HTTP/2 control and data frame updates connection and
// stream state under the state lock without blocking on socket writes.
//
// What: Conn.HandleSettings, HandleGoaway, HandleWindowUpdate,
// HandleRstStream, HandleData, and their stream-slot and admission helpers.
//
// How: mutates State under Core().st, enqueues owed replies and flow-control
// credits for the writer, and wakes affected stream waiters after unlocking.

import std.core
import std.time

Conn.HandleSettings(
    &self,
    nc: Io,
    rp: mut ReadParser,
    ack: bool,
    entries: []u8,
    now: time.Instant,
): Error!void {
    var sg := self.Core().st.Lock(nc).Must()
    st := sg.Mut()
    if ack {
        // The engine sends one SETTINGS, so a later ACK is unsolicited.
        if st.our_settings_acked {
            ChargeControl(st, now) else ce {
                sg.Unlock()
                fail ce
            }
        }
        if !st.our_settings_acked {
            st.our_settings_acked = true
            if st.our_initial_window < InitialWindow {
                delta := st.our_initial_window - InitialWindow
                for i in 0..st.streams.slots.Len() {
                    slot := mut st.streams.slots.ItemsMut()[i]
                    if slot.state == StOpen || slot.state == StHalfLocal {
                        slot.recv_win.Adjust(delta) else {}
                    }
                }
            }
        }
        if st.pending_table_bytes != st.acked_table_bytes {
            st.acked_table_bytes = st.pending_table_bytes
            rp.dec.SetMaxTableSize(st.acked_table_bytes)
        }
        sg.Unlock()
        return
    }
    ChargeControl(st, now) else ce {
        sg.Unlock()
        fail ce
    }
    old_init := st.peer_settings.initial_window
    st.peer_settings.Apply(entries, self.is_client) else ae {
        sg.Unlock()
        fail ae
    }
    new_init := st.peer_settings.initial_window
    if new_init != old_init {
        delta := new_init - old_init
        for i in 0..st.streams.slots.Len() {
            slot := mut st.streams.slots.ItemsMut()[i]
            if slot.state == StOpen || slot.state == StHalfRemote {
                slot.send_win.Adjust(delta) else fe {
                    sg.Unlock()
                    fail fe
                }
            }
        }
        self.WakeBlockedWriters(&st, BlockWindow)
    }
    st.owed.QueueSettingsAck(st.peer_settings.table_bytes) else qe {
        sg.Unlock()
        fail qe
    }
    sg.Unlock()
    self.Core().wr_wake.NotifyOne()
}

Conn.HandleGoaway(&self, nc: Io, last: u32, code: u32, now: time.Instant): Violation!void {
    a := self.heap.Alloc()
    var sg := self.Core().st.Lock(nc).Must()
    st := sg.Mut()
    ChargeControl(st, now) else ce {
        sg.Unlock()
        fail ce
    }
    st.goaway_recvd = true
    if last < st.goaway_last {
        st.goaway_last = last
    }
    st.goaway_code = code
    if self.is_client {
        for i in 0..st.streams.slots.Len() {
            var close_it := false
            var recycle := false
            slot := mut st.streams.slots.ItemsMut()[i]
            if slot.state != StIdle && slot.state != StClosed && Unprocessed(
                slot.id,
                st.goaway_last,
            ) {
                slot.unprocessed = true
                slot.progress.Idle()
                close_it = true
                recycle = slot.refs == 0 && !slot.in_owed
            }
            if close_it {
                st.streams.CloseSlot(i)
                self.WakeStream(i)
            }
            if recycle {
                st.streams.ReleaseSlot(i, a)
            }
        }
        self.Party(PartyDrive).NotifyOne()
    }
    sg.Unlock()
}

// An update that credits no DATA sent is charged even on a stream that no
// longer sends, where it changes nothing.
CheckSlotWindowUpdate(st: mut State, idx: int, increment: u32, now: time.Instant): Violation!int {
    slot := mut st.streams.slots.ItemsMut()[idx]
    if slot.send_gate.Charge(int(increment)) {
        if !st.control_bucket.Take(now) {
            fail Violation(code: EnhanceYourCalm, stream: 0)
        }
    }
    if slot.state == StClosed || slot.state == StHalfLocal {
        return 0
    }
    slot.send_win.Grow(int(increment)) else return 2
    return 1
}

Conn.HandleWindowUpdate(&self, nc: Io, stream: u32, increment: u32, now: time.Instant): Error!void {
    a := self.heap.Alloc()
    var sg := self.Core().st.Lock(nc).Must()
    st := sg.Mut()
    if stream == 0 {
        if increment == 0 {
            sg.Unlock()
            fail Violation(code: ProtocolError, stream: 0)
        }
        if st.conn_send_gate.Charge(int(increment)) {
            ChargeControl(st, now) else ce {
                sg.Unlock()
                fail ce
            }
        }
        st.conn_send_win.Grow(int(increment)) else fe {
            sg.Unlock()
            fail fe
        }
        self.WakeBlockedWriters(&st, BlockWindow)
        sg.Unlock()
        return
    }
    if IsIdleStream(&st, self.is_client, stream) {
        sg.Unlock()
        fail Violation(code: ProtocolError, stream: 0)
    }
    if self.is_client && HasU32(&st.reserved_remote, stream) {
        sg.Unlock()
        fail Violation(code: ProtocolError, stream: 0)
    }
    if increment == 0 {
        if st.reset_set.Has(stream) {
            ChargeControl(st, now) else ce {
                sg.Unlock()
                fail ce
            }
            sg.Unlock()
            return
        }
        widx := st.streams.Find(stream)
        if widx >= 0 {
            MarkStreamError(a, st, widx, ProtocolError, now) else me {
                sg.Unlock()
                fail me
            }
            self.WakeStream(widx)
        } else {
            ChargeReset(st, now) else ce {
                sg.Unlock()
                fail ce
            }
            st.owed.QueueReset(a, stream, ProtocolError) else oe {
                sg.Unlock()
                fail oe
            }
        }
        sg.Unlock()
        self.Core().wr_wake.NotifyOne()
        return
    }
    idx := st.streams.Find(stream)
    if idx < 0 || st.reset_set.Has(stream) {
        // A finished or reset stream takes no credit; an update is free
        // only while it credits DATA the stream was sent.
        charged := if idx >= 0 {
            st.streams.slots.ItemsMut()[idx].send_gate.Charge(int(increment))
        } else {
            st.streams.late.Charge(stream, int(increment))
        }
        if charged {
            ChargeControl(st, now) else ce {
                sg.Unlock()
                fail ce
            }
        }
        sg.Unlock()
        return
    }
    res := CheckSlotWindowUpdate(st, idx, increment, now) else ce {
        sg.Unlock()
        fail ce
    }
    if res == 2 {
        MarkStreamError(a, st, idx, FlowControlError, now) else me {
            sg.Unlock()
            fail me
        }
        self.WakeStream(idx)
        sg.Unlock()
        self.Core().wr_wake.NotifyOne()
        return
    }
    if res == 1 && st.streams.slots.Items()[idx].blocked_on == BlockWindow {
        self.WriterNotify(idx).NotifyOne()
    }
    sg.Unlock()
}

Conn.HandleRstStream(&self, nc: Io, stream: u32, code: u32, now: time.Instant): Error!void {
    a := self.heap.Alloc()
    var sg := self.Core().st.Lock(nc).Must()
    st := sg.Mut()
    if IsIdleStream(&st, self.is_client, stream) {
        sg.Unlock()
        fail Violation(code: ProtocolError, stream: 0)
    }
    _ = RemoveU32(mut st.reserved_remote, stream)
    ChargeReset(st, now) else ce {
        sg.Unlock()
        fail ce
    }
    idx := st.streams.Find(stream)
    if idx >= 0 {
        (recycle, admitted_n, admitted_ids) := ApplyRstStream(st, idx, code, self.is_client)
        if admitted_n > 0 {
            AdmitStreams(st, admitted_ids[0..admitted_n])
        }
        if recycle {
            st.streams.ReleaseSlot(idx, a)
        }
        self.WakeStream(idx)
    }
    sg.Unlock()
    self.Core().wr_wake.NotifyOne()
}

ApplyRstStream(
    st: mut State,
    idx: int,
    code: u32,
    is_client: bool,
): (recycle: bool, admitted_n: int, admitted_ids: [16]u32) {
    slot := mut st.streams.slots.ItemsMut()[idx]
    sid := slot.id
    if is_client && code == NoError && slot.cli_head_ready && slot.cli_eof {
        slot.send_stopped = true
        slot.progress.Idle()
    } else {
        slot.reset = some(code)
        slot.progress.Idle()
    }
    st.streams.CloseSlot(idx)
    var unlink_owed := false
    slot2 := mut st.streams.slots.ItemsMut()[idx]
    var admitted_ids: [16]u32 = [0; 16]
    var admitted_n := 0
    if slot2.admit_reserve > 0 {
        if slot2.admitted {
            admitted_n = st.admission.Return(slot2.admit_reserve, mut admitted_ids)
        } else {
            st.admission.Cancel(sid)
        }
        slot2.admit_reserve = 0
        slot2.admitted = false
    }
    if !is_client && slot2.in_owed && slot2.owed_reset.IsNone() {
        slot2.owed_100 = false
        slot2.owed_credit = 0
        unlink_owed = true
    }
    if unlink_owed {
        UnlinkOwedStream(st, idx)
    }
    slot3 := &st.streams.slots.Items()[idx]
    return (recycle: slot3.refs == 0 && !slot3.in_owed, admitted_n, admitted_ids)
}

CheckDataSlotInner(
    st: mut State,
    idx: int,
    data_len: int,
    wire_len: int,
    end: bool,
    is_client: bool,
    body_limit: int,
): (rc: int, gen_: u32) {
    // Returns rc: 0=ok, 2=err_stream_closed, 3=err_flow, 4=err_proto, 5=too_large_413, 6=append_cli, 7=append_cli_and_recycle.
    slot := mut st.streams.slots.ItemsMut()[idx]
    sgen := slot.gen_
    if slot.state != StOpen && slot.state != StHalfLocal {
        return (rc: 2, gen_: sgen)
    }
    slot.recv_win.Take(wire_len) else return (rc: 3, gen_: sgen)
    if is_client {
        slot.data_recvd += i64(data_len)
        if cl := slot.content_length {
            skip_cl := slot.head_method || slot.cli_head_status == 204 || slot.cli_head_status == 304
            if !skip_cl && (slot.data_recvd > cl || (end && slot.data_recvd != cl)) {
                slot.cli_body_malformed = true
                return (rc: 4, gen_: sgen)
            }
        }
        var eof_recycle := false
        if end {
            slot.cli_eof = true
            st.streams.EndRemote(idx)
            slot2 := &st.streams.slots.Items()[idx]
            eof_recycle = slot2.state == StClosed && slot2.refs == 0 && !slot2.in_owed
        }
        return (rc: if eof_recycle { 7 } else { 6 }, gen_: sgen)
    }
    slot.data_recvd += i64(data_len)
    slot.progress.Moved(data_len)
    if cl := slot.content_length {
        if slot.data_recvd > cl || (end && slot.data_recvd != cl) {
            return (rc: 4, gen_: sgen)
        }
    }
    if slot.data_recvd > i64(body_limit) {
        return (rc: 5, gen_: sgen)
    }
    if end {
        slot.state = StHalfRemote
        slot.progress.Idle()
        if slot.id > st.last_processed_id {
            st.last_processed_id = slot.id
        }
        slot.srv_dispatched = true
        slot.refs = 1
    }
    return (rc: 0, gen_: sgen)
}

CheckDataSlot(
    heap: &Heap,
    st: mut State,
    idx: int,
    data: []u8,
    wire_len: int,
    end: bool,
    is_client: bool,
    body_limit: int,
): OutOfMemory!(rc: int, gen_: u32) {
    // Returns: 0=ok, 1=client_eof_recycled, 2=err_stream_closed, 3=err_flow, 4=err_proto, 5=too_large_413.
    (rc, gen_: sgen) := CheckDataSlotInner(
        st,
        idx,
        data.Len(),
        wire_len,
        end,
        is_client,
        body_limit,
    )
    if rc == 6 || rc == 7 {
        try st.streams.AppendClientData(heap, idx, data)
        if rc == 7 {
            return (rc: 1, gen_: sgen)
        }
        return (rc: 0, gen_: sgen)
    }
    return (rc, gen_: sgen)
}

ReleaseAdmissionOn413(
    st: mut State,
    idx: int,
    stream: u32,
    end: bool,
): (admitted_n: int, admitted_ids: [16]u32) {
    slot := mut st.streams.slots.ItemsMut()[idx]
    slot.progress.Idle()
    var admitted_ids: [16]u32 = [0; 16]
    var admitted_n := 0
    if slot.admit_reserve > 0 {
        if slot.admitted {
            admitted_n = st.admission.Return(slot.admit_reserve, mut admitted_ids)
        } else {
            st.admission.Cancel(stream)
        }
        slot.admit_reserve = 0
        slot.admitted = false
    }
    if !end {
        slot.owed_reset = some(NoError)
        st.reset_set.Add(stream)
    }
    st.streams.CloseSlot(idx)
    return (admitted_n, admitted_ids)
}

Conn.HandleData(
    &self,
    nc: Io,
    stream: u32,
    data: []u8,
    padded: int,
    end: bool,
    now: time.Instant,
    accs: mut HeapList[ServerAcc],
    ready: mut HeapList[int],
): Error!void {
    a := self.heap.Alloc()
    core_ := self.Core()
    wire_len := data.Len() + padded
    var wake_writer := false
    var sg := core_.st.Lock(nc).Must()
    st := sg.Mut()
    st.conn_recv_win.Take(wire_len) else fe {
        sg.Unlock()
        fail fe
    }
    st.conn_recv_credit.Buffered(wire_len)
    inc := st.conn_recv_credit.Owed()
    if inc > 0 {
        st.owed.AddConnCredit(inc)
        st.conn_recv_win.Grow(inc) else {}
        wake_writer = true
    }
    if IsIdleStream(&st, self.is_client, stream) {
        sg.Unlock()
        fail Violation(code: ProtocolError, stream: 0)
    }
    if self.is_client && HasU32(&st.reserved_remote, stream) {
        sg.Unlock()
        fail Violation(code: ProtocolError, stream: 0)
    }
    if data.Len() == 0 && !end {
        ChargeControl(st, now) else ce {
            sg.Unlock()
            fail ce
        }
    }
    // An empty DATA that only ends a dropped stream is charged here; one that
    // does not end it was charged above.
    dropped_empty := data.Len() == 0 && end
    if !self.is_client && st.owed.goaway_sent && stream > st.last_processed_id {
        if dropped_empty {
            ChargeControl(st, now) else ce {
                sg.Unlock()
                fail ce
            }
        }
        sg.Unlock()
        if wake_writer {
            core_.wr_wake.NotifyOne()
        }
        return
    }
    if st.reset_set.Has(stream) {
        if dropped_empty {
            ChargeControl(st, now) else ce {
                sg.Unlock()
                fail ce
            }
        }
        sg.Unlock()
        if wake_writer {
            core_.wr_wake.NotifyOne()
        }
        return
    }
    idx := st.streams.Find(stream)
    if idx < 0 {
        ChargeReset(st, now) else ce {
            sg.Unlock()
            fail ce
        }
        st.owed.QueueReset(a, stream, StreamClosed) else oe {
            sg.Unlock()
            fail oe
        }
        sg.Unlock()
        core_.wr_wake.NotifyOne()
        return
    }
    if !self.is_client && self.stream_bodies {
        (rc: src, wake_writer: swake) := HandleServerStreamData(
            self.heap,
            st,
            idx,
            data,
            wire_len,
            padded,
            end,
            self.lim.body_bytes,
        ) else oe {
            sg.Unlock()
            fail oe
        }
        if src == 2 || src == 3 || src == 4 {
            ecode := if src == 2 { StreamClosed } else if src == 3 { FlowControlError } else { ProtocolError }
            MarkStreamError(a, st, idx, ecode, now) else me {
                sg.Unlock()
                fail me
            }
            sg.Unlock()
            core_.wr_wake.NotifyOne()
            self.WakeStream(idx)
            return
        }
        sg.Unlock()
        if wake_writer || swake {
            core_.wr_wake.NotifyOne()
        }
        self.ServerReaderNotify(idx).NotifyOne()
        return
    }
    (rc, gen_: sgen) := CheckDataSlot(
        self.heap,
        st,
        idx,
        data,
        wire_len,
        end,
        self.is_client,
        self.lim.body_bytes,
    ) else oe {
        sg.Unlock()
        fail oe
    }
    if rc == 1 {
        st.streams.ReleaseSlot(idx, a)
        sg.Unlock()
        self.WakeStream(idx)
        return
    }
    if rc == 2 || rc == 3 || rc == 4 {
        ecode := if rc == 2 { StreamClosed } else if rc == 3 { FlowControlError } else { ProtocolError }
        MarkStreamError(a, st, idx, ecode, now) else me {
            sg.Unlock()
            fail me
        }
        sg.Unlock()
        if !self.is_client && idx < accs.Len() {
            ClearAcc(a, mut accs.ItemsMut()[idx])
        }
        core_.wr_wake.NotifyOne()
        self.WakeStream(idx)
        return
    }
    if rc == 5 {
        // The inline 413 holds no stream slot, so the reset budget bounds it.
        ChargeReset(st, now) else ce {
            sg.Unlock()
            fail ce
        }
        (admitted_n, admitted_ids) := ReleaseAdmissionOn413(st, idx, stream, end)
        if admitted_n > 0 {
            AdmitStreams(st, admitted_ids[0..admitted_n])
        }
        if !end {
            EnqueueOwedStream(st, idx)
        }
        sg.Unlock()
        if !self.is_client && idx < accs.Len() {
            ClearAcc(a, mut accs.ItemsMut()[idx])
        }
        self.SendInlineStatus(nc, stream, 413, true) else {}
        return
    }
    if self.is_client && padded > 0 {
        slot := mut st.streams.slots.ItemsMut()[idx]
        slot.recv_credit.Buffered(padded)
        sinc := slot.recv_credit.Owed()
        if sinc > 0 && slot.state != StClosed && slot.state != StHalfRemote {
            slot.owed_credit += sinc
            slot.recv_win.Grow(sinc) else {}
            EnqueueOwedStream(st, idx)
            wake_writer = true
        }
    }
    sg.Unlock()
    if wake_writer {
        core_.wr_wake.NotifyOne()
    }
    if self.is_client {
        self.Party(ReaderParty(idx)).NotifyOne()
        return
    }
    if idx < accs.Len() {
        acc := mut accs.ItemsMut()[idx]
        if acc.active && acc.gen_ == sgen {
            if data.Len() > 0 {
                if b := mut acc.body {
                    try b.Extend(a, data)
                } else {
                    var nb := HeapList[u8].New(a)
                    onerr nb.Free(a)
                    try nb.Extend(a, data)
                    match core.Replace(mut acc.body, some(nb)) {
                        some(old) { old.Free(a) }
                        none {}
                    }
                }
            }
            if end {
                acc.active = false
                acc.ready = true
                try ready.Push(a, idx)
            }
        }
    }
}

ClearAcc(a: &Alloc, acc: mut ServerAcc) {
    acc.active = false
    acc.ready = false
    if h := mut acc.head {
        h.Reset()
    }
    if b := mut acc.body {
        b.Clear()
    }
    _ = a
}
