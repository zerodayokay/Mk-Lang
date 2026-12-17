// Why: std.fs's Watcher must observe OS file-system changes without holding
// unsafe code in std.fs, without stalling scheduler carriers, and while
// routing cleanly through std.sim when running under a simulated Io.
//
// What: WatchOpen, WatchNext and WatchClose (std-internal).
//
// How: WatchOpen runs sys.WatchOpen on the blocking pool via IoOpWatchOpen and
// wraps the native state pointer and wait handle in a KindWatch HandleRec (or
// returns a simulated Io's foreign handle directly). WatchNext polls
// sys.WatchTryNext and suspends non-blockingly on the task poller via
// ReadyFd (Linux/macOS) or ObjectWait (Windows) whenever no event is ready,
// returning Canceled immediately when io's scope cancels. WatchClose ends both
// native and foreign watch handles through Abandon / CloseRuntimeHandle.

import std.core
import std.raw
import std.sys

const WatchFlagRecursive: i64 = 1
const WatchStatusWouldBlock: i64 = 2
const WatchWaitInfinite: i64 = -1

WatchOpenJob(a: *core.IoCallArgs) {
    unsafe "a is the call's live record" {
        Set(a, sys.WatchOpen(In(a), (*a).w.a != 0))
    }
}

WatchNoopJob(a: *core.IoCallArgs) {
    _ = a
}

/// WatchOpen opens a file-system watcher on p (directory or single file).
/// On success value is the runtime handle (KindWatch natively, KindForeign
/// under std.sim). Pool route. O(subdirs) when recursive, else O(1).
export WatchOpen(io: Io, p: []u8, recursive: bool): core.IoResult {
    var a := CallOf(core.IoOpWatchOpen, core.IoRoutePool, 0, WatchOpenJob)
    a.p = raw.Data(p)
    a.pn = p.Len()
    a.w.a = if recursive { WatchFlagRecursive } else { 0 }
    r := Run(io, mut a)
    if r.err != core.SysErr.None {
        return r
    }
    if !core.IsNative(io) {
        return r
    }
    state := Trunc[uint](r.value)
    wait_h := Trunc[uint](r.os)
    h := NewWatchHandle(state, wait_h)
    if h == 0 {
        sys.WatchClose(state)
        return core.IoResult(value: 0, err: core.SysErr.NoSpace, os: 0)
    }
    return core.IoResult(value: Trunc[i64](h), err: core.SysErr.None, os: 0)
}

/// WatchNext waits for the next change event on watch handle h, writing the
/// event's path bytes into out and filling w.a with core.IoWatch*. When out
/// is too small, w.b is set to 1, value is the needed byte length, and the
/// event stays queued for a retry with a larger buffer. Respects Scope
/// cancellation without losing queued events or leaking OS handles.
export WatchNext(io: Io, h: uint, out: mut []u8, w: mut core.IoWords): core.IoResult {
    if h == 0 {
        return core.IoResult(value: 0, err: core.SysErr.Closed, os: 0)
    }
    if !core.IsNative(io) || IsForeign(h) {
        var a := CallOf(core.IoOpWatchNext, core.IoRouteInline, h, WatchNoopJob)
        a.out = raw.DataMut(out)
        a.outn = out.Len()
        r := Run(io, mut a)
        *w = a.w
        return r
    }
    io.Sleep(core.DurationOf(0)) else return core.IoResult(
        value: 0,
        err: core.SysErr.Canceled,
        os: 0,
    )
    var state: uint = 0
    var wait_h: uint = 0
    unsafe "h is a live KindWatch runtime handle" {
        rec := Rec(h)
        if (*rec).kind != KindWatch {
            return core.IoResult(value: 0, err: core.SysErr.Closed, os: 0)
        }
        state = (*rec).os
        wait_h = Trunc[uint]((*rec).pos)
    }
    for {
        io.Sleep(core.DurationOf(0)) else return core.IoResult(
            value: 0,
            err: core.SysErr.Canceled,
            os: 0,
        )
        *w = Zero[core.IoWords]()
        r := sys.WatchTryNext(state, out, w)
        if r.err != core.SysErr.None || w.b != WatchStatusWouldBlock {
            return IoOf(r)
        }
        if UsesTasks() && !raw.IsNull(CurrentSlot()) {
            if Target.os == Os.Windows {
                ow := ObjectWait(io, wait_h, WatchWaitInfinite)
                if ow.err != core.SysErr.None {
                    return core.IoResult(value: 0, err: ow.err, os: 0)
                }
            } else if Target.os == Os.Linux || Target.os == Os.Macos {
                rr := ReadyFd(io, wait_h, core.IoReadyRead)
                if rr.err != core.SysErr.None {
                    return rr
                }
            } else {
                return core.IoResult(value: 0, err: core.SysErr.Unsupported, os: 0)
            }
        } else {
            sr := sys.WatchWaitSync(state)
            if sr.err != core.SysErr.None {
                return IoOf(sr)
            }
        }
    }
}

/// WatchClose closes watch handle h and frees all associated OS and runtime
/// resources. Not a cancellation point.
export WatchClose(io: Io, h: uint) {
    _ = io
    if h == 0 {
        return
    }
    Abandon(h)
}
