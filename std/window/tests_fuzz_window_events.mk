// Why: a window's events cross from the window thread to the reading task
// through a bounded ring that coalesces motion, drops on overflow and hands
// out IME text the next Poll frees; whatever the interleaving of input and
// Poll and Next, each event must arrive once, in order, with its own text
// and cursors, losses must be counted, and memory must stay bounded.
// What: WfTexts, WfModel, WfNanos, WfSee, WfEmit, WfRun (one run of an
// operation list) and WfFuzz, the fuzz target; the test block
// fuzz_window_events, which runs it over std/testdata/fuzz, and one that
// runs seeded operation lists holding hundreds of IME events each.
// How: a standalone WindowRec takes the events the test emits in place of
// the window thread (EmitImeBytes, EmitEvent), as tests_heap_release.mk's
// IME test does, in a ring of 64 so drops happen. Every event gets its own
// increasing stamp, under which the model keeps what was emitted; each
// delivered event is checked against it, a held IME text is checked again
// after more input arrives, and rt.LiveAllocations bounds the heap after
// every operation and returns to its start once the record is released.

import std.raw
import std.rt
import std.testing
import std.time

// WfTexts are the IME texts the operations pick from: empty, ASCII, 2-, 3-
// and 4-byte scalars, and one of 210 bytes.
const WfTexts = [
    "",
    "a",
    "\u{FF}",
    "\u{65E5}\u{672C}",
    "\u{1F600}x",
    "preedit-\u{65E5}\u{672C}\u{8A9E}",
    "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-\u{1F600}",
]

// WfMax bounds the stamps one run gives out.
const WfMax = 2048

// Kinds the model records under a stamp.
const WfPreedit: u8 = 1
const WfCommit: u8 = 2
const WfKey: u8 = 3
const WfChar: u8 = 4
const WfPointer: u8 = 5
const WfWheel: u8 = 6

// WfModel is what was emitted, by stamp (at = WfBase + stamp), and what
// arrived.
struct WfModel {
    kind: [2048]u8
    text: [2048]u8
    cs: [2048]i32
    ce: [2048]i32
    seen: [2048]bool
    n: int
    last_at: i64
    dropped: int
    arrived: int
}

const WfBase: i64 = 1000

// WfNanos is the monotonic nanoseconds of at.
WfNanos(at: time.Instant): i64 {
    var t := at
    unsafe "time.Instant is a single-field struct holding nanos: i64 of 8 bytes" {
        return raw.Read(raw.PtrCast[time.Instant, i64](raw.OfMut(mut t)))
    }
}

// WfSee checks one delivered event against the model and records it.
WfSee(m: mut WfModel, ev: &Event) {
    at := WfNanos(ev.at)
    Assert(at >= m.last_at)
    m.last_at = at
    k := int(at - WfBase)
    match ev.kind {
        EventKind.Dropped(count) {
            Assert(count > 0)
            m.dropped += count
            return
        }
        _ {}
    }
    Assert(k >= 0 && k < m.n && !m.seen[k])
    m.seen[k] = true
    m.arrived += 1
    match ev.kind {
        EventKind.ImePreedit(text, cursor_start, cursor_end) {
            Assert(m.kind[k] == WfPreedit)
            Assert(text == WfTexts[int(m.text[k])])
            Assert(cursor_start == int(m.cs[k]) && cursor_end == int(m.ce[k]))
        }
        EventKind.ImeCommit(text) {
            Assert(m.kind[k] == WfCommit)
            Assert(text == WfTexts[int(m.text[k])])
        }
        EventKind.Key(key, scancode, down, ..) {
            Assert(m.kind[k] == WfKey)
            Assert(KeyCode(key) == KeyCode(Key.KeyA) && scancode == Trunc[u32](k) && down)
        }
        EventKind.Text(ch) {
            Assert(m.kind[k] == WfChar && ch == Cast[char](0xE9))
        }
        EventKind.Pointer(x, id, ..) {
            Assert(m.kind[k] == WfPointer && x == Cast[f32](k) && id == 0)
        }
        EventKind.Wheel(..) {
            Assert(m.kind[k] == WfWheel)
        }
        _ { Assert(false) }
    }
}

// WfEmit emits one event of kind with the next stamp, as the window thread
// would; false when the run has used every stamp.
WfEmit(r: *WindowRec, m: mut WfModel, kind: u8, text: int, cs: int, ce: int): bool {
    if m.n >= WfMax {
        return false
    }
    k := m.n
    m.n += 1
    m.kind[k] = kind
    m.text[k] = Trunc[u8](text)
    m.cs[k] = Trunc[i32](cs)
    m.ce[k] = Trunc[i32](ce)
    at := WfBase + Cast[i64](k)
    mods := Zero[Mods]()
    if kind == WfPreedit || kind == WfCommit {
        tag := if kind == WfPreedit { TagImePreedit } else { TagImeCommit }
        unsafe "r is unshared; the test task stands in for the window thread" {
            EmitImeBytes(r, at, tag, WfTexts[text].AsBytes(), cs, ce)
        }
    } else if kind == WfKey {
        EmitEvent(
            r,
            at,
            EventKind.Key(
                key: Key.KeyA,
                layout: Key.KeyA,
                scancode: Trunc[u32](k),
                down: true,
                repeat: false,
                mods,
            ),
            true,
        )
    } else if kind == WfChar {
        EmitEvent(r, at, EventKind.Text(ch: Cast[char](0xE9)), true)
    } else if kind == WfPointer {
        EmitEvent(r, at, EventKind.Pointer(x: Cast[f32](k), y: 1.0, id: 0), false)
    } else {
        EmitEvent(r, at, EventKind.Wheel(dx: 0.5, dy: -1.0), false)
    }
    return true
}

// WfBounded asserts the heap holds at most the record, its ring, one IME
// text per ring slot and the IME text last handed out beyond base.
WfBounded(base: (count: int, bytes: int)) {
    live := rt.LiveAllocations()
    Assert(live.count - base.count <= 2 + 64 + 1)
}

// WfRun runs ops, one byte an operation, against a fresh record: emit an
// IME preedit or commit, a key, a character, a pointer move or a wheel
// step; flush what the accumulator holds; Poll once, Poll until empty,
// Next; hold an event across more input; emit a burst that overflows the
// ring. Then it drains the ring, checks every loss was counted and frees
// the record.
WfRun(io: Io, ops: []u8) {
    if !WindowSupported() {
        return
    }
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
    r := AllocWindowRec(o, tbuf, 0, 1) else { Panic("out of memory") }
    var w := Window(rec: Cell[uint].New(raw.Addr(r)))
    var m := Zero[WfModel]()
    nt := WfTexts.Len()
    for d in ops {
        op := int(d % 16)
        arg := int(d >> 4)
        if op <= 2 {
            _ = WfEmit(r, mut m, WfPreedit, arg % nt, arg % 5, arg % 9)
        } else if op <= 4 {
            _ = WfEmit(r, mut m, WfCommit, arg % nt, 0, 0)
        } else if op == 5 {
            _ = WfEmit(r, mut m, WfKey, 0, 0, 0)
        } else if op == 6 {
            _ = WfEmit(r, mut m, WfChar, 0, 0, 0)
        } else if op == 7 {
            _ = WfEmit(r, mut m, WfPointer, 0, 0, 0)
        } else if op == 8 {
            _ = WfEmit(r, mut m, WfWheel, 0, 0, 0)
        } else if op == 9 {
            unsafe "r is unshared; the test task stands in for the window thread" {
                _ = (*r).acc.Flush(&(*r).ring)
            }
        } else if op <= 11 {
            if ev := w.Poll() {
                WfSee(mut m, &ev)
            }
        } else if op == 12 {
            for ev := w.Poll() {
                WfSee(mut m, &ev)
            }
        } else if op == 13 {
            var queued := 0
            unsafe "r is unshared; the test task stands in for the window thread" {
                queued = (*r).ring.RingLen()
            }
            if queued > 0 {
                ev := w.Next(io) else { Panic("Next failed with an event queued") }
                WfSee(mut m, &ev)
            }
        } else if op == 14 {
            if ev := w.Poll() {
                WfSee(mut m, &ev)
                // The text stays the one delivered while more input
                // arrives, the ring overflows and drops free payloads.
                for j in 0..arg + 1 {
                    _ = WfEmit(r, mut m, WfCommit, j % nt, 0, 0)
                }
                k := int(WfNanos(ev.at) - WfBase)
                match ev.kind {
                    EventKind.ImePreedit(text, ..) { Assert(text == WfTexts[int(m.text[k])]) }
                    EventKind.ImeCommit(text) { Assert(text == WfTexts[int(m.text[k])]) }
                    _ {}
                }
            }
        } else {
            for j in 0..64 + arg {
                _ = WfEmit(
                    r,
                    mut m,
                    if j % 2 == 0 { WfCommit } else { WfPreedit },
                    (j + arg) % nt,
                    j % 4,
                    j % 6,
                )
            }
        }
        WfBounded(base)
    }
    // Drain: flush the accumulator until it holds nothing, polling between.
    for _ in 0..8 {
        unsafe "r is unshared; the test task stands in for the window thread" {
            _ = (*r).acc.Flush(&(*r).ring)
        }
        for ev := w.Poll() {
            WfSee(mut m, &ev)
        }
    }
    unsafe "r is unshared; the accumulator is the test task's" {
        Assert(!(*r).acc.has_pending && (*r).acc.dropped == 0)
    }
    var lost_exact := 0
    var lost_coalescable := 0
    for k in 0..m.n {
        if !m.seen[k] {
            if m.kind[k] == WfPointer || m.kind[k] == WfWheel {
                lost_coalescable += 1
            } else {
                lost_exact += 1
            }
        }
    }
    // Every IME, key and character event arrived or was counted in a
    // Dropped; nothing was counted that did not go.
    Assert(lost_exact <= m.dropped)
    Assert(m.dropped <= lost_exact + lost_coalescable)
    Window(rec: cell) := w
    ReleaseWindowRecRef(cell.Load())
    after := rt.LiveAllocations()
    Assert(after.count == base.count && after.bytes == base.bytes)
}

// WfFuzz is the fuzz target: data is the operation list.
WfFuzz(sys: &System, data: []u8) {
    WfRun(sys.io, data)
}

test "fuzz_window_events" (sys: &System) {
    testing.FuzzSys(sys, WfFuzz)
}

test "seeded Poll and Next interleavings over hundreds of IME events keep each text, the order and the heap" (sys: &System) {
    if !WindowSupported() {
        return
    }
    var ops: [1200]u8 = [0; 1200]
    for seed in 1..9 {
        var x: u64 = Cast[u64](seed) *% 0x9E3779B97F4A7C15
        var ime := 0
        for i in 0..ops.Len() {
            x = x *% 6364136223846793005 +% 1442695040888963407
            ops[i] = Trunc[u8](x >> 56)
            if ops[i] % 16 <= 4 || ops[i] % 16 == 15 {
                ime += 1
            }
        }
        Assert(ime >= 100)
        WfRun(sys.io, &ops)
    }
}
