// Why: a clipboard opener can release the lock before the fixture probes it.
// What: clipboard retry tests for both Windows RPCs and for real access errors.
// How: the dedicated carrier holds OpenClipboard(NULL) through the RPC,
// classifies once while still holding it, and releases before classifying again.

import c.windows
import std.core
import std.raw
import std.runtime

ClipboardCloseHeld() {
    unsafe "the dedicated carrier is the thread that acquired the clipboard" {
        Assert(windows.CloseClipboard() != 0)
    }
}

ClipboardBusyError(w: &Window, a: &Alloc, io: Io, read: bool): Error!?Error {
    unsafe "on a dedicated carrier, OpenClipboard(NULL) is paired with CloseClipboard on this same thread" {
        if windows.OpenClipboard(raw.Null[windows.HwndStruct]()) == 0 {
            code := Trunc[i64](windows.GetLastError())
            if code == 5 {
                return none
            }
            fail Os(code)
        }
    }
    defer ClipboardCloseHeld()
    if read {
        if ClipboardReplaced(w) {
            return none
        }
        _ = w.GetClipboard(a, io) else err return try ClipboardStillHeld(w, err)
        Panic("clipboard read succeeded through another thread's lock")
    }
    w.SetClipboard(io, "mk-retry") else err return try ClipboardStillHeld(w, err)
    Panic("clipboard write succeeded through another thread's lock")
}

ClipboardStillHeld(w: &Window, e: Error): Error!?Error {
    match e {
        Os(code) { Assert(code == 5) }
        _ { fail e }
    }
    Assert(!(try ClipboardRetry(w, e, false)))
    return some(e)
}

ClipboardRetryFails(w: &Window, code: i64, retried: bool): bool {
    _ = ClipboardRetry(w, Os(code), retried) else e {
        return match e {
            Os(code: got) { got == code }
            _ { false }
        }
    }
    return false
}

CheckReleasedClipboard(heap: &Heap, io: Io, read: bool, ran: mut bool): Error!void {
    var a := try Arena.New(heap)
    defer a.Free()
    w := try Open(io, HrOptions("mk-clipboard-retry"))
    defer WaitWindowsFreed(io)
    defer w.Close()
    if !(try ClipboardWrite(&w, io, "mk-retry")) {
        return
    }
    e := (try ClipboardBusyError(&w, a.Alloc(), io, read)) else return
    if ClipboardHeld(&w, e) {
        return
    }
    retry := ClipboardRetry(&w, e, false) else {
        Panic("clipboard lock cleared but the fixture did not retry")
    }
    Assert(retry)
    Assert(ClipboardRetryFails(&w, 5, true))
    Assert(ClipboardRetryFails(&w, 6, false))
    if read {
        got := (try ClipboardRead(&w, a.Alloc(), io)) else return
        if got != "mk-retry" && ClipboardReplaced(&w) {
            return
        }
        Assert(got == "mk-retry")
    } else if !(try ClipboardWrite(&w, io, "mk-retry")) {
        return
    }
    *ran = true
}

RunReleasedClipboard(sys: &System, read: bool): Error!void {
    if Target.os != core.Os.Windows {
        return
    }
    var ran := false
    io := runtime.Dedicated(sys.io)
    try scope s := io.ScopeOf[Error]() {
        s.go CheckReleasedClipboard(sys.heap, io, read, mut ran)
    }
    if !ran {
        _ = sys.Print("skip: another thread changed or opened the Windows clipboard\n") else {}
    }
}

test "Windows clipboard write retries after the holder releases before classification" (sys: &System) {
    try RunReleasedClipboard(sys, false)
}

test "Windows clipboard read retries after the holder releases before classification" (sys: &System) {
    try RunReleasedClipboard(sys, true)
}
