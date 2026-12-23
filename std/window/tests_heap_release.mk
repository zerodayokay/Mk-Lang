// Why: the window thread frees a window's record, ring, IME text and RPC
// packets after the caller is done with the window, and Poll frees the IME
// text it handed out before, so each of those frees must reach memory that is
// still the window's, exactly once, whatever the thread is doing meanwhile.
// What: tests that Close, cancelled Opens, a Surface outliving its Window and
// cancelled clipboard reads give every byte back to the process heap, that a
// clipboard read touches the caller's allocator only before it returns, and
// that each IME text stays intact until the next Poll and is freed once.
// How: rt.LiveAllocations before and after, once every WindowRec is freed;
// a recording allocator counts read allocations and calls after return;
// a standalone record takes IME events the test task emits in place of the
// window thread.

import std.atomic
import std.core
import std.raw
import std.rt
import std.time

var HrDone: atomic.Atomic[u32] = atomic.Atomic[u32].New(0)
var HrLate: atomic.Atomic[u32] = atomic.Atomic[u32].New(0)
var HrAllocs: atomic.Atomic[u32] = atomic.Atomic[u32].New(0)

HrOnTime(): bool {
    if HrDone.Load(atomic.Acquire) != 0 {
        _ = HrLate.FetchAdd(1, atomic.AcqRel)
        return false
    }
    return true
}

HrAlloc(ctx: *u8, size: int, align: int): *u8 {
    if !HrOnTime() {
        return raw.Null[u8]()
    }
    unsafe "ctx points to the test's backing arena allocator, live until the window settles" {
        p := core.AllocBytes(&*raw.PtrCast[u8, Alloc](ctx), size, align)
        if !raw.IsNull(p) {
            _ = HrAllocs.FetchAdd(1, atomic.AcqRel)
        }
        return p
    }
}

HrResize(ctx: *u8, p: *u8, old: int, new: int, align: int): bool {
    if !HrOnTime() {
        return false
    }
    unsafe "ctx is the live backing allocator that allocated p" {
        return core.ResizeBytes(&*raw.PtrCast[u8, Alloc](ctx), p, old, new, align)
    }
}

HrFree(ctx: *u8, p: *u8, size: int, align: int) {
    if !HrOnTime() {
        return
    }
    unsafe "ctx is the live backing allocator that allocated p" {
        core.FreeBytes(&*raw.PtrCast[u8, Alloc](ctx), p, size, align)
    }
}

const HrTable = core.AllocTable(alloc: HrAlloc, resize: HrResize, free: HrFree)

HrRecordingAlloc(a: &Alloc): Alloc from a {
    unsafe "a is the backing arena's allocator and lives as long as the recorder" {
        return core.MakeAlloc(raw.PtrCast[Alloc, u8](raw.Of(a)), &HrTable)
    }
}

HrOptions(title: str): WindowOptions {
    return WindowOptions(
        title,
        width: 96,
        height: 64,
        resizable: true,
        fullscreen: Fullscreen.Windowed,
        visible: false,
        focus: false,
        events: 64,
        sealed: 0,
    )
}

// HrSettle waits until the window thread freed every WindowRec.
HrSettle(io: Io) {
    for _ in 0..2000 {
        if LiveWindowRecs.Load(atomic.Acquire) == 0 {
            return
        }
        io.Sleep(time.Millis(2)) else return
    }
}

// HrOpenCanceled opens a window in a scope cancelled after wait_us
// microseconds (at once for 0), racing the window thread's answer.
HrOpenCanceled(io: Io, wait_us: i64): bool {
    var ok := false
    scope sc := io.Scope() {
        if wait_us == 0 {
            sc.Cancel()
        } else {
            sc.CancelAfter(time.Micros(wait_us))
        }
        w := Open(io, HrOptions("mk-hr-cancel")) else e {
            match e {
                Canceled { ok = true }
                _ { ok = false }
            }
            return ok
        }
        w.Close()
        ok = true
    }
    return ok
}

test "Close, cancelled Opens and a Surface past Close give every byte back under a racing window thread" (sys: &System) {
    if Target.os != core.Os.Windows {
        return
    }
    // Start the window thread and let its one-time state settle first.
    warm := try Open(sys.io, HrOptions("mk-hr-warm"))
    warm.Close()
    HrSettle(sys.io)
    base := rt.LiveAllocations()

    for i in 0..16 {
        {
            w := try Open(sys.io, HrOptions("mk-hr-close"))
            defer w.Close()
            w.SetTitle("mk-hr-close-2") else {}
            w.SetSize(80 + i, 60) else {}
        }
        Assert(HrOpenCanceled(sys.io, 0))
        Assert(HrOpenCanceled(sys.io, Cast[i64](i) * 150))
    }

    s := try Open(sys.io, HrOptions("mk-hr-surface"))
    _ = s.MonitorInfo(sys.io) else {}
    surf := s.Surface() else e {
        s.Close()
        fail e
    }
    s.Close()
    surf.Close()

    HrSettle(sys.io)
    Assert(LiveWindowRecs.Load(atomic.Acquire) == 0)
    after := rt.LiveAllocations()
    Assert(after.count == base.count && after.bytes == base.bytes)
}

// HrClip passes the recorder directly to GetClipboard, in a scope cancelled
// after wait_us microseconds (never for a negative wait_us).
HrClip(w: &Window, a: &Alloc, io: Io, wait_us: i64): Error!?str from a {
    scope sc := io.Scope() {
        if wait_us >= 0 {
            sc.CancelAfter(time.Micros(wait_us))
        }
        defer HrDone.Store(1, atomic.Release)
        return try ClipboardRead(w, a, io)
    }
}

HrClipRounds(sys: &System): Error!void {
    var ar := try Arena.New(sys.heap)
    defer ar.Free()
    a := HrRecordingAlloc(ar.Alloc())
    w := try Open(sys.io, HrOptions("mk-hr-clip"))
    defer HrSettle(sys.io)
    defer w.Close()
    if !(try ClipboardWrite(&w, sys.io, "mk-hr")) {
        _ = sys.Print("skip: Windows clipboard is open in another thread\n") else {}
        return
    }
    for i in 0..12 {
        HrDone.Store(0, atomic.Release)
        got := HrClip(&w, &a, sys.io, if i == 0 { -1 } else { Cast[i64](i - 1) * 100 }) else e {
            match e {
                Canceled {
                    if i == 0 {
                        fail e
                    }
                    continue
                }
                _ { fail e }
            }
        }
        text := got else {
            _ = sys.Print("skip: Windows clipboard is open in another thread\n") else {}
            return
        }
        if i == 0 {
            if text != "mk-hr" {
                if ClipboardReplaced(&w) {
                    _ = sys.Print("skip: another window replaced the Windows clipboard contents\n") else {}
                    return
                }
                Panic("clipboard read returned unexpected text")
            }
            if HrAllocs.Load(atomic.Acquire) == 0 {
                Panic("clipboard read did not allocate through the caller")
            }
        }
    }
}

test "A clipboard read calls the caller's allocator only before it returns, cancelled or not" (sys: &System) {
    if Target.os != core.Os.Windows {
        return
    }
    warm := try Open(sys.io, HrOptions("mk-hr-warm"))
    warm.Close()
    HrSettle(sys.io)
    base := rt.LiveAllocations()
    HrLate.Store(0, atomic.Release)
    HrAllocs.Store(0, atomic.Release)

    try HrClipRounds(sys)
    HrDone.Store(0, atomic.Release)
    Assert(HrLate.Load(atomic.Acquire) == 0)
    Assert(LiveWindowRecs.Load(atomic.Acquire) == 0)
    after := rt.LiveAllocations()
    Assert(after.count == base.count && after.bytes == base.bytes)
}

HrText(i: int): str {
    if i % 3 == 0 {
        return "preedit-日本"
    }
    if i % 3 == 1 {
        return "commit-😀"
    }
    return "x"
}

test "Poll keeps each IME text intact until the next IME event and frees every one once" (sys: &System) {
    if !WindowSupported() {
        return
    }
    _ = sys
    base := rt.LiveAllocations()
    tbuf: [255]u8 = [0; 255]
    r := try AllocWindowRec(DefaultWindowOptions, tbuf, 0, 1)
    var w := Window(rec: Cell[uint].New(raw.Addr(r)))
    var seen := 0
    for i in 0..150 {
        unsafe "r is unshared; the test task stands in for the window thread" {
            EmitImeBytes(
                r,
                1000 + Cast[i64](i),
                if i % 3 == 0 { TagImePreedit } else { TagImeCommit },
                HrText(i).AsBytes(),
                0,
                7,
            )
            if i % 4 == 0 {
                EmitImeBytes(r, 5000 + Cast[i64](i), TagImeCommit, HrText(i + 1).AsBytes(), 0, 0)
            }
        }
        for ev := w.Poll() {
            match ev.kind {
                EventKind.ImePreedit(text, cursor_start, cursor_end) {
                    Assert(text == "preedit-日本" && cursor_start == 0 && cursor_end == 7)
                }
                EventKind.ImeCommit(text) {
                    Assert(text == "commit-😀" || text == "x" || text == "preedit-日本")
                }
                _ { Assert(false) }
            }
            seen += 1
        }
    }
    Assert(seen == 150 + 38)
    unsafe "r is unshared; leave two events queued for the release to free" {
        EmitImeBytes(r, 9000, TagImePreedit, "left-preedit".AsBytes(), 1, 4)
        EmitImeBytes(r, 9001, TagImeCommit, "left-commit".AsBytes(), 0, 0)
    }
    Window(rec: cell) := w
    ReleaseWindowRecRef(cell.Load())
    after := rt.LiveAllocations()
    Assert(after.count == base.count && after.bytes == base.bytes)
}
