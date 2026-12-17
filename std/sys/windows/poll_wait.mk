// Why: child-process exit waits, kernel object readiness waits, and accepts on
// shared-port inherited listeners cannot post directly to the process IOCP
// port, so they bridge through Win32 one-shot registered waits.
//
// What: ProcState, SubmitProcWait, ProcFired, ProcCancel, ProcExit,
// PollRelease, SharedPort, ShareEventClose, ShareFired, and ShareArm.
//
// How: registers WT_EXECUTEINWAITTHREAD | WT_EXECUTEONLYONCE waits whose
// callbacks post the operation OVERLAPPED to the IOCP port, and cleans up with
// blocking UnregisterWaitEx in PollRelease.

import std.raw

// A child wait (OpProcWait) or object wait (OpReady) keeps the registered wait
// at OsWait and its state word at OsProcState: 0 idle (before the submission,
// or after a failed one), 1 armed, 2 the object signalled / process ended
// (ProcFired posted the packet), 3 cancelled (ProcCancel posted it), 4 fired
// after cancel (ProcFired saw ProcCancelled after the signal was consumed),
// 5 timed out (ProcFired with timed != 0 posted the packet). The one packet
// comes from whichever of the two Cas(1, ..) wins, so exactly one completion
// arrives, and a cancel before the submission or after the completion finds
// no 1 and does nothing. The callback reads only the state word and the port;
// the registered wait lives until the task's PollRelease, whose blocking
// UnregisterWaitEx waits out a callback still running, so the os area (in
// the task's frame) outlives every callback. This is the child wait of
// libuv's uv_process (RegisterWaitForSingleObject, WT_EXECUTEINWAITTHREAD,
// WT_EXECUTEONLYONCE) and of tokio's Windows child: a waiting child holds
// no thread of this process (the system's wait thread serves 63 waits).
const OsWait: int = 40
const OsProcState: int = 64
const ProcArmed: u32 = 1
const ProcEnded: u32 = 2
const ProcCancelled: u32 = 3
const ProcCancelledFired: u32 = 4
const ProcTimedOut: u32 = 5
const WtExecuteInWaitThread: u32 = 4
const WtExecuteOnlyOnce: u32 = 8
const Infinite: u32 = 0xFFFF_FFFF
const WaitFailed: u32 = 0xFFFF_FFFF

ProcState(o: *u8): *raw.Atomic[u32] {
    unsafe "the state word of op's os area, 4-byte aligned" {
        return raw.PtrCast[u8, raw.Atomic[u32]](raw.Offset(o, OsProcState))
    }
}

// SubmitProcWait: a process that has ended or an object already signalled
// finishes at once; else a one-shot registered wait posts op's packet when
// it fires or times out. OpReady uses op.pos as timeout_ns (negative: forever).
SubmitProcWait(op: *Op, o: *u8): bool {
    unsafe "kernel32; op is the caller's pending operation" {
        h := (*op).h
        wf := WaitForSingleObject(h, 0)
        if wf == 0 {
            (*op).res = if (*op).kind == OpReady { Ok(0) } else { ProcExit(h) }
            return false
        }
        if (*op).kind == OpReady && (*op).pos == 0 {
            if wf == WaitTimeout {
                (*op).res = Ok(1)
                return false
            }
            if wf == WaitFailed {
                (*op).res = LastError()
                return false
            }
        }
        ms: u32 = if (*op).kind == OpReady && (*op).pos >= 0 { Millis((*op).pos) } else { Infinite }
        // Armed before the wait exists, so its callback finds 1. Edge: the
        // Store is sequentially consistent with the callback's and the
        // cancel's Cas (every atomic here is SC).
        (*ProcState(o)).Store(ProcArmed)
        if RegisterWaitForSingleObject(raw.PtrCast[
            u8,
            uint,
        ](raw.Offset(o, OsWait)), h, ProcFired, o, ms,
            WtExecuteInWaitThread | WtExecuteOnlyOnce) == 0 {
            r := LastError()
            // A cancel that ran meanwhile already posted the packet: that
            // is op's completion, so op is pending after all.
            if !(*ProcState(o)).Cas(ProcArmed, 0) {
                return true
            }
            (*op).res = r
            return false
        }
        return true
    }
}

// ProcFired is the registered wait's callback, on the system's wait thread
// (a foreign thread: atomics and one system call only). Edge: its Cas from
// armed is the one-completion rule's; when a signal arrived after ProcCancel
// won (timed == 0), Cas(ProcCancelled, ProcCancelledFired) records it for
// PollRelease after UnregisterWaitEx waits out this callback.
ProcFired(o: *u8, timed: u8) {
    unsafe "o is the os area of a pending op, alive until PollRelease" {
        if timed != 0 {
            if (*ProcState(o)).Cas(ProcArmed, ProcTimedOut) {
                _ = PostQueuedCompletionStatus(Port(), 0, 0, o)
            }
            return
        }
        if (*ProcState(o)).Cas(ProcArmed, ProcEnded) {
            _ = PostQueuedCompletionStatus(Port(), 0, 0, o)
            return
        }
        _ = (*ProcState(o)).Cas(ProcCancelled, ProcCancelledFired)
    }
}

// ProcCancel posts the Canceled packet of a pending child wait (above).
ProcCancel(o: *u8) {
    unsafe "o is the os area of a pending op" {
        if (*ProcState(o)).Cas(ProcArmed, ProcCancelled) {
            // The status (STATUS_CANCELLED, hrtimer.mk's) is written before
            // the post; the dequeuer reads it after (the port's edge).
            Put64(o, 0, u64(StatusCancelled))
            _ = PostQueuedCompletionStatus(Port(), 0, 0, o)
        }
    }
}

// ProcExit is the exit code of the ended process h (a u32, as Windows
// keeps it).
ProcExit(h: uint): OsResult {
    var code: u32 = 0
    unsafe "kernel32; code is a u32 in this frame" {
        if GetExitCodeProcess(h, raw.OfMut(mut code)) == 0 {
            return LastError()
        }
    }
    return Ok(i64(code))
}

/// PollRelease releases what a submission of op keeps past its completion,
/// once its Await is over (the task calls it after a child wait and after an
/// accept on a shared-port listener, whatever the answer): the registered
/// wait (at OsWait for a child wait, at OsShareWait for a shared accept) and
/// a shared accept's event. The blocking form of UnregisterWaitEx
/// (INVALID_HANDLE_VALUE) returns after a callback still running has
/// returned, and no callback starts after it, so op's frame may go. A wait
/// that never registered (a finish at once, a cancel before the submission)
/// is 0. Any other op holds nothing.
/// O(1) system calls (UnregisterWaitEx blocks while a callback still runs);
/// allocates nothing.
export PollRelease(op: *Op) {
    o := OsArea(op)
    unsafe "kernel32; op's Await is over, so op is this thread's" {
        var at := OsWait
        if (*op).kind == OpAccept {
            if (*op).pos != SharedPort {
                return
            }
            at = OsShareWait
        } else if (*op).kind != OpProcWait && (*op).kind != OpReady {
            return
        }
        w := Trunc[uint](Get64(o, at))
        if w != 0 {
            _ = UnregisterWaitEx(w, InvalidHandle)
            Put64(o, at, 0)
        }
        if (*op).kind == OpReady && (*ProcState(o)).Load() == ProcCancelledFired {
            (*op).len = 1
        }
        if (*op).kind == OpAccept {
            ShareEventClose(o)
        }
    }
}

/// A shared-port listener (Supervise's child): a socket inherited
/// from another process stays associated with that process's completion
/// port (the association belongs to the file object, and a second
/// CreateIoCompletionPort fails), so an AcceptEx on it would post its packet
/// to the parent's port. Its accepts (op.pos SharedPort) are issued with an
/// event whose low bit is set, which queues no packet anywhere, and a
/// one-shot registered wait on the event posts the op's OVERLAPPED to this
/// process's port (libuv's UV_HANDLE_EMULATE_IOCP). The accepted socket is a
/// new file object and is attached here as usual. The event is at OVERLAPPED
/// offset 24 (hEvent, low bit set), the registered wait at OsShareWait (after
/// the two address slots).
export const SharedPort: i64 = 1
const OsShareWait: int = 152

// ShareEventClose closes a shared accept's event, if it has one.
ShareEventClose(o: *u8) {
    ev := Get64(o, 24) & 0xFFFF_FFFF_FFFF_FFFE
    if ev != 0 {
        unsafe "kernel32; the event is this op's" {
            _ = CloseHandle(Trunc[uint](ev))
        }
        Put64(o, 24, 0)
    }
}

// ShareFired is a shared accept's callback on the system's wait thread (a
// foreign thread: one system call). The kernel wrote the OVERLAPPED's
// status before it set the event; the post hands op to a dequeuer here.
ShareFired(o: *u8, timed: u8) {
    unsafe "kernel32; o is the os area of a pending accept, alive until PollRelease" {
        _ = PostQueuedCompletionStatus(Port(), 0, 0, o)
    }
}

// ShareArm registers the wait of a pending shared accept. When it cannot,
// the accept is cancelled and waited for here (CancelIoEx, then the event),
// so nothing is left pending, and op fails at once.
ShareArm(op: *Op, o: *u8): bool {
    unsafe "kernel32; op's accept is pending" {
        ev := Trunc[uint](Get64(o, 24) & 0xFFFF_FFFF_FFFF_FFFE)
        if RegisterWaitForSingleObject(raw.PtrCast[
            u8,
            uint,
        ](raw.Offset(o, OsShareWait)), ev, ShareFired, o, Infinite,
            WtExecuteInWaitThread | WtExecuteOnlyOnce) != 0 {
            return true
        }
        r := LastError()
        _ = CancelIoEx((*op).h, o)
        _ = WaitForSingleObject(ev, Infinite)
        ShareEventClose(o)
        _ = CloseSocketRaw(Trunc[uint](Get64(o, OsSock)))
        (*op).res = r
        return false
    }
}
