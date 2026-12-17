// Why: HTTP/2 frames arrive over a byte stream and must be reassembled,
// bounded, HPACK-decoded in strict wire order, validated against connection
// and stream state machines, and dispatched in batches without per-frame
// allocation or blocking on socket writes.
//
// What: ReadBuf, ServerAcc, ReadParser, ReadState, ReadAndDispatch,
// DispatchBuffered, HandleParseViolation, DispatchFrame and FinishHeaderBlock.
//
// How: ReadState separates ReadBuf (the 8 KiB..16,393-byte receive buffer)
// from ReadParser (HPACK decoder, CONTINUATION assembly and scratch_block) so
// parsed frames borrowing ReadBuf never conflict with mutating ReadParser;
// per-frame handlers live in read_frames.mk and read_headers.mk.

import std.core
import std.http.fields
import std.task
import std.time

const ReadBufInit: int = 8192

linear view struct ReadBuf {
    buf: HeapList[u8]
    start: int
    end: int
    magic_off: int
}

ReadBuf.New(a: &Alloc, is_client: bool): OutOfMemory!ReadBuf {
    var buf := HeapList[u8].New(a)
    onerr buf.Free(a)
    try EnsureLen(a, mut buf, ReadBufInit)
    return ReadBuf(buf, start: 0, end: 0, magic_off: if is_client { 24 } else { 0 })
}

ReadBuf.Free(self, a: &Alloc) {
    ReadBuf(buf, ..) := self
    buf.Free(a)
}

ReadBuf.Compact(mut self) {
    if self.start == 0 {
        return
    }
    rem := self.end - self.start
    if rem > 0 {
        items := self.buf.ItemsMut()
        for i in 0..rem {
            items[i] = items[self.start + i]
        }
    }
    self.start = 0
    self.end = rem
}

ReadBuf.NeedMore(&self, is_client: bool): Violation!bool {
    if !is_client && self.magic_off < 24 {
        avail := self.end - self.start
        check := if avail < 24 - self.magic_off { avail } else { 24 - self.magic_off }
        for i in 0..check {
            if self.buf.Items()[self.start + i] != Preface[self.magic_off + i] {
                fail Violation(code: ProtocolError, stream: 0)
            }
        }
        if avail <= 24 - self.magic_off {
            return true
        }
    }
    off := if !is_client && self.magic_off < 24 { self.start + (24 - self.magic_off) } else { self.start }
    h := ParseHeader(self.buf.Items()[off..self.end]) else return true
    if h.length > InitialSettings.max_frame {
        fail Violation(code: FrameSizeError, stream: 0)
    }
    return (self.end - off) < 9 + h.length
}

linear view struct ServerAcc {
    active: bool
    ready: bool
    gen_: u32
    head: ?fields.FieldBlock
    body: ?HeapList[u8]
}

impl Free for ServerAcc {
    Free(self, a: &Alloc) {
        ServerAcc(head, body, ..) := self
        match head {
            some(h) { h.Free(a) }
            none {}
        }
        match body {
            some(b) { b.Free(a) }
            none {}
        }
    }
}

EnsureServerAcc(a: &Alloc into accs, accs: mut HeapList[ServerAcc], idx: int): OutOfMemory!void {
    for accs.Len() <= idx {
        var acc := ServerAcc(head: none, body: none, ..zero)
        accs.Push(a, acc) else e {
            acc.Free(a)
            fail e
        }
    }
}

linear view struct ReadParser {
    preface_done: bool
    cont_stream: u32
    cont_count: int
    cont_end_stream: bool
    cont_kind: u8
    cont_promised: u32
    dec: fields.Decoder
    scratch_block: fields.FieldBlock
}

ReadParser.New(a: &Alloc, header_bytes: int): OutOfMemory!ReadParser {
    var dec := try fields.Decoder.New(a, fields.DefaultTableBytes, header_bytes)
    onerr dec.Free(a)
    return ReadParser(
        dec,
        scratch_block: fields.FieldBlock.New(a),
        ..zero
    )
}

ReadParser.Free(self, a: &Alloc) {
    ReadParser(dec, scratch_block, ..) := self
    dec.Free(a)
    var sb := scratch_block
    sb.Free(a)
}

linear view struct ReadState {
    rbuf: ReadBuf
    hblock: HeapList[u8]
    rp: ReadParser
}

ReadState.New(a: &Alloc, header_bytes: int, is_client: bool): OutOfMemory!ReadState {
    var rb := try ReadBuf.New(a, is_client)
    onerr rb.Free(a)
    rp := try ReadParser.New(a, header_bytes)
    return ReadState(rbuf: rb, hblock: HeapList[u8].New(a), rp)
}

ReadState.Free(self, a: &Alloc) {
    ReadState(rbuf, hblock, rp) := self
    rbuf.Free(a)
    hblock.Free(a)
    rp.Free(a)
}

ReadState.Seed(mut self, a: &Alloc into self, pre: []u8): OutOfMemory!void {
    if pre.Len() > self.rbuf.buf.Len() {
        try EnsureLen(a, mut self.rbuf.buf, pre.Len())
    }
    (mut self.rbuf.buf.ItemsMut()[0..pre.Len()]).CopyFrom(pre)
    self.rbuf.start = 0
    self.rbuf.end = pre.Len()
}

ReadState.ShrinkIdle(mut self, a: &Alloc into self) {
    if self.rbuf.start == self.rbuf.end {
        self.rbuf.start = 0
        self.rbuf.end = 0
        if self.rbuf.buf.Len() > ReadBufInit {
            var nb := HeapList[u8].New(a)
            var ok := true
            EnsureLen(a, mut nb, ReadBufInit) else {
                ok = false
            }
            if ok {
                old := core.Replace(mut self.rbuf.buf, nb)
                old.Free(a)
            } else {
                nb.Free(a)
            }
        }
        if self.hblock.Len() == 0 {
            old_hb := core.Replace(mut self.hblock, HeapList[u8].New(a))
            old_hb.Free(a)
        }
    }
}

IsIdleStream(st: &State, is_client: bool, stream: u32): bool {
    if stream == 0 {
        return false
    }
    odd := (stream & 1) == 1
    if is_client {
        return if odd { stream >= st.next_stream_id } else { stream > st.highest_peer_id }
    }
    return if odd { stream > st.highest_peer_id } else { true }
}

HasU32(list: &HeapList[u32], v: u32): bool {
    for x in list.Items() {
        if x == v {
            return true
        }
    }
    return false
}

RemoveU32(list: mut HeapList[u32], v: u32): bool {
    for i, x in list.Items() {
        if x == v {
            _ = list.Remove(i)
            return true
        }
    }
    return false
}

ChargeReset(st: mut State, now: time.Instant): Violation!void {
    if !st.reset_bucket.Take(now) {
        fail Violation(code: EnhanceYourCalm, stream: 0)
    }
}

ChargeControl(st: mut State, now: time.Instant): Violation!void {
    if !st.control_bucket.Take(now) {
        fail Violation(code: EnhanceYourCalm, stream: 0)
    }
}

// ChargeDiscarded charges a frame the engine drops unread to the control
// budget.
Conn.ChargeDiscarded(&self, nc: Io, now: time.Instant): Violation!void {
    var sg := self.Core().st.Lock(nc).Must()
    st := sg.Mut()
    ChargeControl(st, now) else ce {
        sg.Unlock()
        fail ce
    }
    sg.Unlock()
}

MarkStreamError(
    a: &Alloc,
    st: mut State,
    idx: int,
    code: u32,
    now: time.Instant,
): Violation|OutOfMemory!void {
    try ChargeReset(st, now)
    var admitted_ids: [16]u32 = [0; 16]
    admitted_n := MarkSlotReset(st, idx, code, mut admitted_ids)
    if admitted_n > 0 {
        AdmitStreams(st, admitted_ids[0..admitted_n])
    }
    EnqueueOwedStream(st, idx)
}

MarkSlotReset(st: mut State, idx: int, code: u32, admitted_ids: mut []u32): int {
    slot := mut st.streams.slots.ItemsMut()[idx]
    sid := slot.id
    slot.owed_reset = some(code)
    slot.reset = some(code)
    slot.progress.Idle()
    reserve := slot.admit_reserve
    was_admitted := slot.admitted
    slot.admit_reserve = 0
    slot.admitted = false
    st.reset_set.Add(sid)
    st.streams.CloseSlot(idx)
    if reserve > 0 {
        if was_admitted {
            return st.admission.Return(reserve, admitted_ids)
        }
        st.admission.Cancel(sid)
    }
    return 0
}

// ReadAndDispatch reads up to one socket batch (if needed) under deadline and
// dispatches all complete frames in rd.rbuf. Returns false on clean EOF.
Conn.ReadAndDispatch(
    &self,
    io: Io,
    nc: Io,
    deadline: ?time.Duration,
    accs: mut HeapList[ServerAcc],
    ready: mut HeapList[int],
): Error!bool {
    a := self.heap.Alloc()
    core_ := self.Core()
    var rg := core_.rd.Lock(nc).Must()
    rd := rg.Mut()
    need := rd.rbuf.NeedMore(self.is_client) else e {
        rg.Unlock()
        self.FailConn(nc, e, some(e.code), false)
        fail e
    }
    if need {
        rd.rbuf.Compact()
        var target := ReadBufInit
        off := if !self.is_client && rd.rbuf.magic_off < 24 { 24 - rd.rbuf.magic_off } else { 0 }
        if rd.rbuf.end - rd.rbuf.start >= off + 9 {
            if h := ParseHeader(rd.rbuf.buf.Items()[rd.rbuf.start + off..rd.rbuf.end]) {
                if off + 9 + h.length > target {
                    target = off + 9 + h.length
                }
            }
        }
        if target > rd.rbuf.buf.Len() {
            EnsureLen(a, mut rd.rbuf.buf, target) else e {
                rg.Unlock()
                self.FailConn(nc, e, none, true)
                fail e
            }
        }
        var n := 0
        var rerr: ?Error = none
        var expired := false
        cap := rd.rbuf.buf.Len()
        if dl := deadline {
            scope s := io.Scope() {
                s.CancelAfter(dl)
                n = self.NetConn().Read(io, mut rd.rbuf.buf.ItemsMut()[rd.rbuf.end..cap]) else e {
                    rerr = some(e)
                    canceled := match e {
                        Canceled { true }
                        _ { false }
                    }
                    expired = task.LimitHit(&s, canceled)
                    0
                }
            }
        } else {
            n = self.NetConn().Read(io, mut rd.rbuf.buf.ItemsMut()[rd.rbuf.end..cap]) else e {
                rerr = some(e)
                0
            }
        }
        if e := rerr {
            rg.Unlock()
            if expired {
                fail time.TimedOut
            }
            match e {
                Canceled { fail Canceled }
                _ {
                    self.FailConn(nc, e, none, true)
                    fail e
                }
            }
        }
        if n == 0 {
            partial := rd.rbuf.end > rd.rbuf.start || !rd.rp.preface_done || rd.rp.cont_stream != 0
            rg.Unlock()
            if partial {
                self.FailConn(nc, Closed, none, true)
                fail Closed
            }
            return false
        }
        rd.rbuf.end += n
    }
    self.DispatchBuffered(nc, rd, accs, ready) else e {
        rg.Unlock()
        match e {
            Violation(code, ..) { self.FailConn(nc, e, some(code), false) }
            _ { self.FailConn(nc, e, none, true) }
        }
        fail e
    }
    idle: bool
    {
        sg := self.Core().st.Lock(nc).Must()
        defer sg.Unlock()
        idle = sg.Ref().streams.active == 0
    }
    if idle {
        rd.ShrinkIdle(a)
    }
    rg.Unlock()
    if self.is_client {
        self.FlushWrites(io) else {}
    }
    return true
}

Conn.DispatchBuffered(
    &self,
    nc: Io,
    rd: mut ReadState,
    accs: mut HeapList[ServerAcc],
    ready: mut HeapList[int],
): Error!void {
    for rd.rbuf.start < rd.rbuf.end {
        if !self.is_client && rd.rbuf.magic_off < 24 {
            avail := rd.rbuf.end - rd.rbuf.start
            need := 24 - rd.rbuf.magic_off
            take := if avail < need { avail } else { need }
            for i in 0..take {
                if rd.rbuf.buf.Items()[rd.rbuf.start + i] != Preface[rd.rbuf.magic_off + i] {
                    fail Violation(code: ProtocolError, stream: 0)
                }
            }
            rd.rbuf.start += take
            rd.rbuf.magic_off += take
            if rd.rbuf.magic_off < 24 {
                break
            }
            continue
        }
        h := ParseHeader(rd.rbuf.buf.Items()[rd.rbuf.start..rd.rbuf.end]) else break
        if h.length > InitialSettings.max_frame {
            fail Violation(code: FrameSizeError, stream: 0)
        }
        total := 9 + h.length
        if rd.rbuf.end - rd.rbuf.start < total {
            break
        }
        var handled_bad := false
        f := Parse(
            &h,
            rd.rbuf.buf.Items()[rd.rbuf.start..rd.rbuf.start + total],
            InitialSettings.max_frame,
        ) else ve {
            try self.HandleParseViolation(nc, &rd.rp, ve)
            handled_bad = true
            Frame.Unknown(kind: 0, stream: 0)
        }
        if handled_bad {
            rd.rbuf.start += total
            continue
        }
        try self.DispatchFrame(nc, mut rd.hblock, mut rd.rp, f, accs, ready)
        rd.rbuf.start += total
    }
}

Conn.HandleParseViolation(&self, nc: Io, rp: &ReadParser, ve: Violation): Error!void {
    a := self.heap.Alloc()
    if rp.cont_stream != 0 {
        fail Violation(code: ProtocolError, stream: 0)
    }
    if ve.stream == 0 {
        fail ve
    }
    now := time.Now(nc)
    var sg := self.Core().st.Lock(nc).Must()
    st := sg.Mut()
    if IsIdleStream(&st, self.is_client, ve.stream) {
        sg.Unlock()
        fail Violation(code: ve.code, stream: 0)
    }
    ChargeReset(st, now) else ce {
        sg.Unlock()
        fail ce
    }
    idx := st.streams.Find(ve.stream)
    if idx >= 0 {
        MarkStreamError(a, st, idx, ve.code, now) else me {
            sg.Unlock()
            fail me
        }
        self.WakeStream(idx)
    } else if !st.reset_set.Has(ve.stream) {
        st.owed.QueueReset(a, ve.stream, ve.code) else oe {
            sg.Unlock()
            fail oe
        }
    }
    sg.Unlock()
    self.Core().wr_wake.NotifyOne()
}

Conn.DispatchFrame(
    &self,
    nc: Io,
    hblock: mut HeapList[u8],
    rp: mut ReadParser,
    f: Frame,
    accs: mut HeapList[ServerAcc],
    ready: mut HeapList[int],
): Error!void {
    a := self.heap.Alloc()
    now := time.Now(nc)
    if !rp.preface_done {
        match f {
            .Settings(ack, ..) {
                if ack {
                    fail Violation(code: ProtocolError, stream: 0)
                }
                rp.preface_done = true
            }
            _ {
                fail Violation(code: ProtocolError, stream: 0)
            }
        }
    }
    if rp.cont_stream != 0 {
        match f {
            .Continuation(stream, block, end_headers) {
                if stream != rp.cont_stream {
                    fail Violation(code: ProtocolError, stream: 0)
                }
                rp.cont_count += if block.Len() == 0 && !end_headers { 2 } else { 1 }
                if rp.cont_count > MaxContinuations {
                    fail Violation(code: EnhanceYourCalm, stream: 0)
                }
                if hblock.Len() + block.Len() > self.lim.header_bytes {
                    fail Violation(code: EnhanceYourCalm, stream: 0)
                }
                try hblock.Extend(a, block)
                if end_headers {
                    try self.FinishHeaderBlock(nc, hblock, rp, now, accs, ready)
                }
                return
            }
            _ {
                fail Violation(code: ProtocolError, stream: 0)
            }
        }
    }
    match f {
        .Continuation {
            fail Violation(code: ProtocolError, stream: 0)
        }
        .Settings(ack, entries) {
            try self.HandleSettings(nc, rp, ack, entries, now)
        }
        .Ping(ack, data) {
            // The engine sends no PING of its own, so every ACK is unsolicited.
            var sg := self.Core().st.Lock(nc).Must()
            st := sg.Mut()
            ChargeControl(st, now) else ce {
                sg.Unlock()
                fail ce
            }
            if !ack {
                st.owed.QueuePing(data) else pe {
                    sg.Unlock()
                    fail pe
                }
            }
            sg.Unlock()
            if !ack {
                self.Core().wr_wake.NotifyOne()
            }
        }
        .Goaway(last, code, ..) {
            try self.HandleGoaway(nc, last, code, now)
        }
        .WindowUpdate(stream, increment) {
            try self.HandleWindowUpdate(nc, stream, increment, now)
        }
        .Priority {
            var sg := self.Core().st.Lock(nc).Must()
            st := sg.Mut()
            ChargeControl(st, now) else ce {
                sg.Unlock()
                fail ce
            }
            sg.Unlock()
        }
        .RstStream(stream, code) {
            try self.HandleRstStream(nc, stream, code, now)
        }
        .Data(stream, data, padded, end) {
            try self.HandleData(nc, stream, data, padded, end, now, accs, ready)
        }
        .Headers(stream, block, end_headers, end_stream, ..) {
            if block.Len() > self.lim.header_bytes {
                fail Violation(code: EnhanceYourCalm, stream: 0)
            }
            if end_headers {
                try self.DispatchHeaderSection(
                    nc,
                    rp,
                    TypeHeaders,
                    stream,
                    0,
                    block,
                    end_stream,
                    now,
                    accs,
                    ready,
                )
                return
            }
            hblock.Clear()
            try hblock.Extend(a, block)
            rp.cont_stream = stream
            rp.cont_count = 0
            rp.cont_end_stream = end_stream
            rp.cont_kind = TypeHeaders
            rp.cont_promised = 0
        }
        .PushPromise(stream, promised, block, end_headers) {
            if block.Len() > self.lim.header_bytes {
                fail Violation(code: EnhanceYourCalm, stream: 0)
            }
            if end_headers {
                try self.DispatchHeaderSection(
                    nc,
                    rp,
                    TypePushPromise,
                    stream,
                    promised,
                    block,
                    false,
                    now,
                    accs,
                    ready,
                )
                return
            }
            hblock.Clear()
            try hblock.Extend(a, block)
            rp.cont_stream = stream
            rp.cont_count = 0
            rp.cont_end_stream = false
            rp.cont_kind = TypePushPromise
            rp.cont_promised = promised
        }
        .Unknown {
            try self.ChargeDiscarded(nc, now)
        }
    }
}

Conn.FinishHeaderBlock(
    &self,
    nc: Io,
    hblock: mut HeapList[u8],
    rp: mut ReadParser,
    now: time.Instant,
    accs: mut HeapList[ServerAcc],
    ready: mut HeapList[int],
): Error!void {
    stream := rp.cont_stream
    end_stream := rp.cont_end_stream
    kind := rp.cont_kind
    promised := rp.cont_promised
    rp.cont_stream = 0
    rp.cont_count = 0
    self.DispatchHeaderSection(
        nc,
        rp,
        kind,
        stream,
        promised,
        hblock.Items(),
        end_stream,
        now,
        accs,
        ready,
    ) else e {
        hblock.Clear()
        fail e
    }
    hblock.Clear()
}
