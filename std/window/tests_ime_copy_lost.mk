// Why: when the window thread cannot allocate the copy of an IME text, that
// event is lost; the Dropped marker counting it must come after every older
// event, carry the lost event's stamp, and leave nothing allocated.
// What: test blocks for Accumulator.Drop over a bare Ring, and for
// EmitImeCopy given no buffer on a standalone WindowRec: with a motion event
// pending, with nothing pending, with a full ring, and with empty text,
// which needs no buffer and is delivered.
// How: stamps increase in emission order; each block pops or polls every
// event and checks its kind, stamp, count and text in order. The WindowRec
// block also checks that the heap returns to where it started once the
// record is released.

import std.raw
import std.rt

test "Accumulator.Drop puts a pending motion event before the Dropped marker it stamps" (sys: &System) {
    ring := try RingNew(sys.heap, 64)
    defer ring.RingClose(sys.heap)
    var acc := AccumulatorNew()
    // A pending pointer move, then a lost event.
    _ = acc.Record(&ring, PackEventKind(100, EventKind.Pointer(x: 1.0, y: 2.0, id: 0)))
    acc.Drop(&ring, 200)
    _ = acc.Flush(&ring)
    a := ring.RingPop() else { Panic("the pending pointer move is missing") }
    Assert(a.tag == TagPointer && a.at_nanos == 100)
    d := ring.RingPop() else { Panic("the Dropped marker is missing") }
    Assert(d.tag == TagDropped && d.at_nanos == 200 && d.p0 == 1)
    Assert(!ring.RingPop().IsSome())
    // Nothing pending: the marker alone.
    acc.Drop(&ring, 300)
    _ = acc.Flush(&ring)
    e := ring.RingPop() else { Panic("the Dropped marker is missing") }
    Assert(e.tag == TagDropped && e.at_nanos == 300 && e.p0 == 1)
    Assert(!ring.RingPop().IsSome())
    // A full ring: the pending move is lost too, and one marker, stamped
    // with the later loss, counts both once the ring has room.
    for k in 0..64 {
        Assert(acc.Record(
            &ring,
            PackEventKind(400 + Cast[i64](k), EventKind.Text(ch: Cast[char](0x61))),
        ))
    }
    _ = acc.Record(&ring, PackEventKind(500, EventKind.Pointer(x: 3.0, y: 4.0, id: 0)))
    acc.Drop(&ring, 600)
    Assert(!acc.Flush(&ring))
    for k in 0..64 {
        t := ring.RingPop() else { Panic("a text event is missing") }
        Assert(t.tag == TagText && t.at_nanos == 400 + Cast[i64](k))
    }
    Assert(acc.Flush(&ring))
    f := ring.RingPop() else { Panic("the Dropped marker is missing") }
    Assert(f.tag == TagDropped && f.at_nanos == 600 && f.p0 == 2)
    Assert(!ring.RingPop().IsSome())
}

// IclDropped asserts ev is a Dropped marker of count stamped at.
IclDropped(ev: &Event, at: i64, count: int) {
    Assert(WfNanos(ev.at) == at)
    match ev.kind {
        EventKind.Dropped(count: got) { Assert(got == count) }
        _ { Assert(false) }
    }
}

test "an IME text whose copy could not be allocated is counted after older events, with its own stamp" (sys: &System) {
    if !WindowSupported() {
        return
    }
    _ = sys
    base := rt.LiveAllocations()
    o := WindowOptions(
        title: "",
        width: 0,
        height: 0,
        resizable: true,
        fullscreen: Fullscreen.Windowed,
        visible: false,
        focus: false,
        events: 64,
        sealed: 0,
    )
    tbuf: [255]u8 = [0; 255]
    r := try AllocWindowRec(o, tbuf, 0, 1)
    var w := Window(rec: Cell[uint].New(raw.Addr(r)))
    // A pending pointer move, a commit whose copy failed, a commit copied.
    EmitEvent(r, 100, EventKind.Pointer(x: 1.0, y: 2.0, id: 0), false)
    unsafe "r is unshared; the test task stands in for the window thread" {
        EmitImeCopy(r, 200, TagImeCommit, raw.Null[u8](), "lost".AsBytes(), 0, 0)
        EmitImeBytes(r, 300, TagImeCommit, "kept".AsBytes(), 0, 0)
    }
    p := w.Poll() else { Panic("the pointer move is missing") }
    Assert(WfNanos(p.at) == 100)
    match p.kind {
        EventKind.Pointer(x, y, ..) { Assert(x == 1.0 && y == 2.0) }
        _ { Assert(false) }
    }
    d := w.Poll() else { Panic("the Dropped marker is missing") }
    IclDropped(&d, 200, 1)
    c := w.Poll() else { Panic("the copied commit is missing") }
    Assert(WfNanos(c.at) == 300)
    match c.kind {
        EventKind.ImeCommit(text) { Assert(text == "kept") }
        _ { Assert(false) }
    }
    Assert(!w.Poll().IsSome())
    // Nothing pending: the marker alone.
    unsafe "r is unshared; the test task stands in for the window thread" {
        EmitImeCopy(r, 400, TagImePreedit, raw.Null[u8](), "lost".AsBytes(), 1, 2)
    }
    e := w.Poll() else { Panic("the Dropped marker is missing") }
    IclDropped(&e, 400, 1)
    Assert(!w.Poll().IsSome())
    // A full ring: the pending move is lost with the text; one marker,
    // stamped with the text's loss, counts both once the ring has room.
    for k in 0..64 {
        EmitEvent(r, 500 + Cast[i64](k), EventKind.Text(ch: Cast[char](0xE9)), true)
    }
    EmitEvent(r, 600, EventKind.Pointer(x: 3.0, y: 4.0, id: 0), false)
    unsafe "r is unshared; the test task stands in for the window thread" {
        EmitImeCopy(r, 700, TagImeCommit, raw.Null[u8](), "lost".AsBytes(), 0, 0)
    }
    for k in 0..64 {
        t := w.Poll() else { Panic("a text event is missing") }
        Assert(WfNanos(t.at) == 500 + Cast[i64](k))
    }
    Assert(!w.Poll().IsSome())
    unsafe "r is unshared; the test task stands in for the window thread" {
        Assert((*r).acc.Flush(&(*r).ring))
    }
    f := w.Poll() else { Panic("the Dropped marker is missing") }
    IclDropped(&f, 700, 2)
    Assert(!w.Poll().IsSome())
    // Empty text needs no buffer: it is delivered, not counted.
    unsafe "r is unshared; the test task stands in for the window thread" {
        EmitImeCopy(r, 800, TagImePreedit, raw.Null[u8](), "".AsBytes(), 0, 0)
    }
    g := w.Poll() else { Panic("the empty preedit is missing") }
    Assert(WfNanos(g.at) == 800)
    match g.kind {
        EventKind.ImePreedit(
            text,
            cursor_start,
            cursor_end,
        ) { Assert(text == "" && cursor_start == 0 && cursor_end == 0) }
        _ { Assert(false) }
    }
    Assert(!w.Poll().IsSome())
    unsafe "r is unshared; the accumulator is the test task's" {
        Assert(!(*r).acc.has_pending && (*r).acc.dropped == 0)
    }
    Window(rec: cell) := w
    ReleaseWindowRecRef(cell.Load())
    after := rt.LiveAllocations()
    Assert(after.count == base.count && after.bytes == base.bytes)
}
