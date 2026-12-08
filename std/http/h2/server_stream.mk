// Why: HTTP/2 server handlers that stream request bodies must receive each
// request as soon as its HEADERS arrive and read DATA incrementally under
// bounded per-stream flow control, never buffering a multi-megabyte upload.
//
// What: SetupServerSlotStreaming, HandleServerStreamData, Conn.ServerStreaming,
// and Conn.ReadRequest.
//
// How: reuses Stream.cli_pages (16 KiB recycled pages) and Stream.recv_credit
// (half-window WINDOW_UPDATEs) so the peer cannot send ahead of the stream's
// receive window; enforces body_bytes and Content-Length as DATA arrives and
// wakes the handler via the stream's server-reader Notify.

import std.core
import std.net
import std.time

// SetupServerSlotStreaming initializes a newly allocated server stream slot
// for incremental body reading (stream_bodies mode). Unlike buffered mode,
// it dispatches the stream immediately on HEADERS without reserving body_bytes
// from admission or expanding the receive window beyond lim.window.
SetupServerSlotStreaming(
    st: mut State,
    idx: int,
    cl_val: ?i64,
    is_head: bool,
    expect_100: bool,
    end_stream: bool,
    now: time.Instant,
): (need_owed: bool, gen_: u32) {
    var need_owed := false
    slot := mut st.streams.slots.ItemsMut()[idx]
    slot.refs = 1
    slot.content_length = cl_val
    slot.head_method = is_head
    slot.expect_100 = expect_100
    slot.srv_dispatched = true
    slot.srv_too_large = false
    slot.cli_eof = end_stream
    if slot.id > st.last_processed_id {
        st.last_processed_id = slot.id
    }
    if end_stream {
        slot.state = StHalfRemote
        slot.progress.Idle()
    } else {
        slot.state = StOpen
        slot.progress.Pending(now)
        if expect_100 {
            slot.owed_100 = true
            need_owed = true
        }
    }
    return (need_owed: need_owed, gen_: slot.gen_)
}

// HandleServerStreamData processes one DATA frame on a streaming server
// connection under st's lock. Returns rc: 0=ok, 2=stream_closed, 3=flow_error,
// 4=protocol_error, plus whether the writer should wake for padded credit.
HandleServerStreamData(
    heap: &Heap,
    st: mut State,
    idx: int,
    data: []u8,
    wire_len: int,
    padded: int,
    end: bool,
    body_limit: int,
): OutOfMemory!(rc: int, wake_writer: bool) {
    slot := mut st.streams.slots.ItemsMut()[idx]
    if slot.state != StOpen && slot.state != StHalfLocal {
        return (rc: 2, wake_writer: false)
    }
    slot.recv_win.Take(wire_len) else {
        return (rc: 3, wake_writer: false)
    }
    if slot.srv_too_large {
        if end {
            slot.cli_eof = true
            slot.progress.Idle()
            st.streams.EndRemote(idx)
        }
        return (rc: 0, wake_writer: false)
    }
    slot.data_recvd += i64(data.Len())
    slot.progress.Moved(data.Len())
    if cl := slot.content_length {
        if slot.data_recvd > cl || (end && slot.data_recvd != cl) {
            slot.cli_body_malformed = true
            return (rc: 4, wake_writer: false)
        }
    }
    if slot.data_recvd > i64(body_limit) {
        slot.srv_too_large = true
        slot.progress.Idle()
        if end {
            slot.cli_eof = true
            st.streams.EndRemote(idx)
        }
        return (rc: 0, wake_writer: false)
    }
    if data.Len() > 0 {
        try st.streams.AppendClientData(heap, idx, data)
    }
    var wake_writer := false
    if padded > 0 {
        slot2 := mut st.streams.slots.ItemsMut()[idx]
        slot2.recv_credit.Buffered(padded)
        sinc := slot2.recv_credit.Owed()
        if sinc > 0 && !end && slot2.state != StClosed && slot2.state != StHalfRemote {
            slot2.owed_credit += sinc
            slot2.recv_win.Grow(sinc) else {}
            EnqueueOwedStream(st, idx)
            wake_writer = true
        }
    }
    if end {
        slot3 := mut st.streams.slots.ItemsMut()[idx]
        slot3.cli_eof = true
        slot3.progress.Idle()
        st.streams.EndRemote(idx)
    }
    return (rc: 0, wake_writer: wake_writer)
}

/// A streaming server connection: delivers each Request to Serve / ServeInto
/// as soon as its HEADERS arrive (with an empty body) so handlers can stream
/// request DATA via ReadRequest under bounded per-stream flow control.
export Conn.ServerStreaming(h: &Heap, io: Io, conn: net.Conn into h, l: Limits, pre: []u8): Error!Box[Conn] from h, conn {
    return try InitServerConn(h, io, conn, l, pre, true)
}

/// Reads streaming request body bytes of server stream s into buf: returns
/// the byte count read, or 0 at END_STREAM. Updates stream receive credit and
/// wakes Writer to send WINDOW_UPDATE frames as data is consumed. Errors:
/// TooLarge when body_bytes is exceeded, BadField on Content-Length mismatch
/// or malformed trailers, net.StreamReset, net.Error, Canceled.
export Conn.ReadRequest(&self, io: Io, s: StreamRef, buf: mut []u8): Error!int {
    if buf.Len() == 0 {
        core.SyncCancel(io) else {
            fail Canceled
        }
        return 0
    }
    nc := io.NoCancel()
    h_alloc := self.heap.Alloc()
    core_ := self.Core()
    for {
        var sg := core_.st.Lock(nc).Must()
        st := mut *sg.Mut()
        if s.index < 0 || s.index >= st.streams.slots.Len() {
            f := st.fault
            sg.Unlock()
            if err := f {
                fail err
            }
            fail Closed
        }
        var stale := false
        var too_large := false
        var bad_body := false
        var eof := false
        var rst_code: ?u32 = none
        conn_fault := st.fault
        var copied := 0
        var wake_writer := false
        if st.streams.slots.Items()[s.index].gen_ != s.gen_ || st.streams.slots.Items()[s.index].state == StIdle {
            stale = true
        }
        if !stale {
            too_large = st.streams.slots.Items()[s.index].srv_too_large
            if !too_large {
                copied = st.streams.ReadClientData(h_alloc, s.index, buf)
                if copied > 0 {
                    slot := mut st.streams.slots.ItemsMut()[s.index]
                    slot.recv_credit.Consumed(copied)
                    inc := slot.recv_credit.Owed()
                    if inc > 0 && slot.state != StClosed && slot.state != StHalfRemote {
                        slot.owed_credit += inc
                        slot.recv_win.Grow(inc) else {}
                        wake_writer = true
                    }
                } else {
                    slot := &st.streams.slots.Items()[s.index]
                    bad_body = slot.cli_body_malformed
                    eof = slot.cli_eof
                    rst_code = slot.reset
                }
            }
        }
        if wake_writer {
            EnqueueOwedStream(st, s.index)
        }
        sg.Unlock()
        if too_large {
            fail TooLarge
        }
        if copied > 0 {
            if wake_writer {
                core_.wr_wake.NotifyOne()
            }
            return copied
        }
        if bad_body {
            fail BadField
        }
        if eof {
            return 0
        }
        if rc := rst_code {
            fail net.StreamReset(code: u64(rc))
        }
        if err := conn_fault {
            fail err
        }
        if stale {
            fail Closed
        }
        try self.ServerReaderNotify(s.index).Wait(io)
    }
}
