// Why: the scheduler runs tasks on OS threads (carriers and the blocking
// pool) and parks idle threads, which on Windows needs its own calls.
//
// What: ThreadStart, ThreadInit, ThreadYield, the semaphores SemInit,
// SemWait and SemPost, ThreadInterrupt, and ThreadMade with the table of
// the threads ThreadStart made.
//
// How: CreateThread with a stack reservation, a stack guarantee set per
// thread for the overflow report, and kernel semaphores whose timed waits
// wait again until a deadline by Now() has passed, since a millisecond
// wait can end early. Tasks never block a thread here. ThreadStart closes
// the HANDLE CreateThread gives (ThreadStartJoin keeps it); each thread
// holds a handle to itself and its id in a table while its entry runs,
// and closes that handle when the entry returns, so a thread that has
// ended holds no handle. The table answers the fault handler's test of
// whose thread faulted (ThreadMade) and ThreadInterrupt's lookup by id;
// an ending thread frees its entry only once no lookup reads its handle.

import std.raw

// GuaranteeBytes is the stack the overflow exception may use.
const GuaranteeBytes: u32 = 32768
// StackReservation is STACK_SIZE_PARAM_IS_A_RESERVATION.
const StackReservation: u32 = 0x10000
// WaitTimeout is WAIT_TIMEOUT.
const WaitTimeout: u32 = 0x102
// MaxI64 is i64's largest value.
const MaxI64: i64 = 0x7FFF_FFFF_FFFF_FFFF
// SemMaxCount is a semaphore's largest count: the kernel semaphore's
// maximum (CreateSemaphoreW's i32), at which Sem.count saturates too.
const SemMaxCount: i32 = 0x7FFF_FFFF
// MaxThreadStack is the largest stack ThreadStart takes (1 TiB, both
// targets): far above any stack std asks for, and far below the sizes at
// which stack + the guard page would overflow.
const MaxThreadStack: int = 1 << 40
// CurrentThread is GetCurrentThread's pseudo-handle, (HANDLE)-2.
const CurrentThread: uint = 0xFFFF_FFFF_FFFF_FFFE

/// ThreadStart runs entry(arg) on a new thread with a stack reservation of
/// stack bytes. value is the thread's id (as on Linux), the value
/// ThreadInterrupt takes; no handle is left open: the thread holds its own
/// while its entry runs and closes it when the entry returns. stack is 1 to
/// MaxThreadStack bytes (CreateThread rounds it up to whole pages, as the
/// Linux variant does); anything else is refused with
/// ERROR_INVALID_PARAMETER (Other) before anything is made, as on Linux (0
/// would have been the image's default reservation here and a fault on
/// Linux; StackArg).
/// O(1) system calls; reserves the thread's stack, kept for its life, and
/// commits one page for the start record, which the new thread frees.
export ThreadStart(entry: fn(*u8), arg: *u8, stack: int): OsResult {
    return Start(entry, arg, stack, false)
}

// Start is ThreadStart and ThreadStartJoin: keep gives the CreateThread
// HANDLE as value, open, for ThreadJoin; otherwise it is closed and value
// is the thread's id.
Start(entry: fn(*u8), arg: *u8, stack: int, keep: bool): OsResult {
    if stack <= 0 || stack > MaxThreadStack {
        return Fail(87)
    }
    unsafe "kernel32; the start record lives until the thread has read it" {
        rec := raw.PtrCast[
            u8,
            ThreadRec,
        ](VirtualAlloc(raw.Null[u8](), 4096, MemCommit | MemReserve, PageReadWrite))
        if raw.IsNull(rec) {
            return LastError()
        }
        raw.Write(rec, ThreadRec(entry, arg, own: if keep { 0 } else { 1 }))
        var tid: u32 = 0
        h := CreateThread(raw.Null[u8](), Trunc[uint](stack), MkThreadStart, raw.PtrCast[
            ThreadRec,
            u8,
        ](rec), StackReservation,
            raw.OfMut(mut tid))
        if h == 0 {
            r := LastError()
            _ = VirtualFree(raw.PtrCast[ThreadRec, u8](rec), 0, MemRelease)
            return r
        }
        if keep {
            return Ok(Trunc[i64](h))
        }
        // Closing a thread's handle does not end the thread.
        _ = CloseHandle(h)
        return Ok(i64(tid))
    }
}

struct ThreadRec {
    entry: fn(*u8)
    arg: *u8
    // own: 1 when the thread holds a handle to itself (ThreadStart's, whose
    // HANDLE is closed); 0 for ThreadStartJoin's, whose HANDLE its joiner
    // holds, so such a thread adds no handle and ThreadInterrupt finds none.
    own: u64
}

// MkThreadStart is the LPTHREAD_START_ROUTINE of every thread std starts.
// The thread's id, and for ThreadStart's a handle to itself, are in the
// table (MadeEnter) while its entry runs; MadeLeave closes the handle.
MkThreadStart(p: *u8): u32 {
    unsafe "p is the ThreadRec ThreadStart wrote" {
        rec := raw.Read(raw.PtrCast[u8, ThreadRec](p))
        _ = VirtualFree(p, 0, MemRelease)
        _ = ThreadInit()
        var self: uint = 0
        me := GetCurrentProcess()
        if rec.own != 0 && DuplicateHandle(
            me,
            CurrentThread,
            me,
            raw.OfMut(mut self),
            0,
            0,
            DuplicateSameAccess,
        ) == 0 {
            self = 0
        }
        k := MadeEnter(self)
        f := rec.entry
        f(rec.arg)
        MadeLeave(k, self)
    }
    return 0
}
// MadeSlots is how many live threads ThreadStart made the table holds:
// more than std runs at once (256 carriers, the blocking pool's 1,024
// threads and a few of its own).
const MadeSlots: int = 2048

// MadeTable holds the ids of the live threads ThreadStart made, one word
// each, 0 for a free word (no thread's id is 0), MadeClaiming while a
// thread fills its entry or leaves it; hs holds each thread's handle to
// itself, and users counts the ThreadInterrupt calls reading an entry's
// handle. Only a thread itself stores its id, and it frees the word before
// it ends: std ends no thread it made but by its entry's return.
struct MadeTable {
    ids: [2048]u32
    hs: [2048]u64
    users: [2048]u32
}

var Made: MadeTable = Zero[MadeTable]()

// MadeClaiming marks an id word whose entry is being filled or left:
// thread ids are multiples of four, so no thread's id is 1.
const MadeClaiming: u32 = 1

// MadeWord is word k of the table, as an atomic.
MadeWord(k: int): &raw.Atomic[u32] {
    unsafe "Made is static; a u32 has raw.Atomic[u32]'s layout, and every access to these words is atomic" {
        return &*raw.PtrCast[u32, raw.Atomic[u32]](raw.Of(&Made.ids[k]))
    }
}

// MadeHandle is entry k's handle word, as an atomic.
MadeHandle(k: int): &raw.Atomic[u64] {
    unsafe "Made is static; a u64 has raw.Atomic[u64]'s layout, and every access to these words is atomic" {
        return &*raw.PtrCast[u64, raw.Atomic[u64]](raw.Of(&Made.hs[k]))
    }
}

// MadeUsers is entry k's count of readers of its handle, as an atomic.
MadeUsers(k: int): &raw.Atomic[u32] {
    unsafe "Made is static; a u32 has raw.Atomic[u32]'s layout, and every access to these words is atomic" {
        return &*raw.PtrCast[u32, raw.Atomic[u32]](raw.Of(&Made.users[k]))
    }
}

// MadeEnter stores the calling thread's id and h, its handle to itself,
// in a free entry of the table and gives its index, or -1 when every
// entry is held (ThreadMade then answers false for the thread, and
// ThreadInterrupt does not find it). The handle is stored before the id,
// so a reader that finds the id finds this thread's handle.
// O(MadeSlots); allocates nothing.
MadeEnter(h: uint): int {
    me := Trunc[u32](ThreadId())
    for k in 0..MadeSlots {
        // Edge: seq_cst; the Cas from 0 gives the entry to this thread,
        // and the Store of the id after the handle publishes both.
        if MadeWord(k).Load() == 0 && MadeWord(k).Cas(0, MadeClaiming) {
            MadeHandle(k).Store(u64(h))
            MadeWord(k).Store(me)
            return k
        }
    }
    return -1
}

// MadeLeave frees the entry MadeEnter gave (nothing for -1) and closes h,
// the thread's handle to itself (nothing for 0). The id is replaced by
// MadeClaiming first, which no lookup matches; a ThreadInterrupt that
// counted itself in users before that store may still read and use the
// handle, so the close, and the store of 0 that frees the entry for
// another thread, wait until users is 0.
MadeLeave(k: int, h: uint) {
    if k >= 0 {
        // Edge: seq_cst; this store and ThreadInterrupt's Add then Load
        // of the id: either it sees MadeClaiming, or this Load of users
        // sees its count.
        MadeWord(k).Store(MadeClaiming)
        for MadeUsers(k).Load() != 0 {
            ThreadYield()
        }
    }
    if h != 0 {
        unsafe "h is this thread's own handle, used by no one now" {
            _ = CloseHandle(h)
        }
    }
    if k >= 0 {
        // Edge: seq_cst; the entry is free only after the handle is
        // closed: a reader that sees this 0 or a later id reads no handle
        // of this thread.
        MadeWord(k).Store(0)
    }
}

// ThreadMade is whether the calling thread is one ThreadStart made whose
// entry is running: a carrier, a blocking-pool thread or another of std's
// own. A foreign thread (the host's, a system DLL's or a C library's own)
// answers false, and so does one started while the table was full. The
// fault handler's stack test (MkStack). A thread's id is unique while it
// runs, and only it stores its own, so a word holding it is this thread's
// own write, read in program order. Loads and GetCurrentThreadId, which
// leaves the thread's last error as it was; no lock, no allocation.
// O(MadeSlots).
ThreadMade(): bool {
    me := Trunc[u32](ThreadId())
    // Edge: FaultHook stores main_tid before publishing the vectored handler.
    main := Faults.main_tid.Load()
    if main != 0 && me == main {
        return true
    }
    for k in 0..MadeSlots {
        // Edge: as above; another thread's word never holds this id.
        if MadeWord(k).Load() == me {
            return true
        }
    }
    return false
}
/// ThreadInit sets the stack guarantee the overflow report runs in, as a
/// thread starts; false when Windows refuses it.
/// The vectored handler is process-wide and installed by FaultHook.
/// O(1) system calls; allocates nothing.
export ThreadInit(): bool {
    unsafe "kernel32; g is a u32 in this frame" {
        var g: u32 = GuaranteeBytes
        return SetThreadStackGuarantee(raw.OfMut(mut g)) != 0
    }
}

/// ThreadYield gives the CPU to another ready thread, if there is one.
/// O(1): one system call; allocates nothing.
export ThreadYield() {
    unsafe "a kernel32 call that passes no memory, only values and handles" {
        _ = SwitchToThread()
    }
}

// The count's protocol: SemWait takes a count with one atomic add of -1;
// the old value > 0 was a post, so no system call is made. Otherwise the
// waiter is now counted (count < 0) and sleeps on the kernel semaphore.
// SemPost adds its counts with one compare-and-swap, and only for the
// waiters it covers (the old value < 0) releases the kernel semaphore. So a
// post to a pool thread that spins (PoolSpin), or to a carrier that has not
// gone to sleep, costs no kernel call on either side, and no wake is lost:
// the kernel semaphore keeps a release made before its waiter sleeps. A
// waiter whose time passes takes itself off the count while it is still
// negative. Once a post has covered it (count >= 0) the release is made or
// coming, but it is not the waiter's own: a later waiter's add may come
// after that Load and take the release first (SemSteal), and its add puts
// the count below 0 again. So the waiter only tries the kernel semaphore,
// yields while the release may still be on its way, and loads the count
// again, never waiting for a release past its deadline (Preshing's
// lightweight semaphore). Every access is sequentially consistent:
// the poster's compare-and-swap is the count's release, which the waiter's
// add (or, for a sleeper, the kernel semaphore) acquires.

/// SemInit makes s ready to use, before it is shared; false when the OS
/// has no semaphore to give.
/// O(1): one system call; creates one kernel semaphore object.
export SemInit(s: mut Sem): bool {
    unsafe "a kernel32 call that passes no memory, only values and handles" {
        h := CreateSemaphoreW(raw.Null[u8](), 0, SemMaxCount, raw.Null[u16]())
        if h == 0 {
            return false
        }
        // Edge: initializes count before s is published to other threads.
        s.count.Store(0)
        s.h = h
        return true
    }
}

/// SemWait takes one count, waiting up to timeout_ns nanoseconds; false when
/// the time passed first. A negative timeout waits forever, and so does a
/// timeout whose end passes i64's largest value (Linux's Deadline). A
/// finite wait returns false only once its deadline by Now() has passed, as
/// the Linux variant's does: one WaitForSingleObject waits at most
/// 0xFFFF_FFFE ms (Millis), short of a timeout of 49.7 days or more, and its
/// milliseconds run on the interrupt clock, which can end a wait before
/// Now() reaches its deadline (PollWait's early end); so a call that times
/// out early waits again for the rest (SemLong). WAIT_FAILED (a handle that
/// is not a semaphore) is false at once.
/// O(1): no system call when a count is there (the protocol above), else
/// the wait; allocates nothing.
export SemWait(s: &Sem, timeout_ns: i64): bool {
    // Edge: the add acquires the poster's compare-and-swap (above).
    if s.count.Add(-1) > 0 {
        return true
    }
    if SemSleep(s, timeout_ns) {
        return true
    }
    for {
        // Edge: none for the Load, which only seeds the Cas.
        c := s.count.Load()
        if c >= 0 {
            // A post covered this waiter, but another waiter may take the
            // release (the protocol above): take one only if it is there.
            var r: u32 = 0
            unsafe "a kernel32 call that passes no memory, only values and handles" {
                r = WaitForSingleObject(s.h, 0)
            }
            if r == 0 {
                return true
            }
            if r != WaitTimeout {
                return false
            }
            // The poster's release may not be made yet: let it run.
            ThreadYield()
            continue
        }
        // Edge: seq_cst cancel of our waiter count paired with SemPost's Cas.
        if s.count.Cas(c, c + 1) {
            return false
        }
    }
}

// SemSleep waits on s's kernel semaphore up to timeout_ns (SemWait's
// rules); false when the time passed first or the wait failed.
SemSleep(s: &Sem, timeout_ns: i64): bool {
    unsafe "a kernel32 call that passes no memory, only values and handles" {
        if timeout_ns < 0 {
            return WaitForSingleObject(s.h, 0xFFFF_FFFF) == 0
        }
        now := Now()
        if timeout_ns > MaxI64 - now {
            return WaitForSingleObject(s.h, 0xFFFF_FFFF) == 0
        }
        deadline := now + timeout_ns
        var left := timeout_ns
        for {
            var ms := Millis(left)
            if ms > 2 && TestPoint(8) {
                ms = 2
            }
            r := WaitForSingleObject(s.h, ms)
            if r == 0 {
                return true
            }
            if r != WaitTimeout {
                return false
            }
            left = deadline - Now()
            if left <= 0 {
                return false
            }
        }
    }
}

/// SemPost adds n counts, saturating at the maximum SemInit gave (2^31 - 1),
/// as the Linux variant does, and wakes the waiters they cover. Only those
/// cost a system call: ReleaseSemaphore for as many as the count was
/// below 0 (the protocol above), at most n.
/// O(1) system calls; allocates nothing.
export SemPost(s: &Sem, n: u32) {
    if n == 0 {
        return
    }
    max := i64(SemMaxCount)
    for {
        // Edge: none for the Load, which only seeds the Cas.
        v := s.count.Load()
        if v >= max {
            return
        }
        var add := i64(n)
        if add > max - v {
            add = max - v
        }
        // Edge: the Cas that adds is the count's release (above).
        if s.count.Cas(v, v + add) {
            if v < 0 {
                wake := if add < -v { add } else { -v }
                unsafe "a kernel32 call that passes no memory, only values and handles" {
                    _ = ReleaseSemaphore(s.h, Trunc[i32](wake), raw.Null[i32]())
                }
            }
            return
        }
    }
}

// Millis rounds a timeout up to whole milliseconds; negative is INFINITE.
Millis(ns: i64): u32 {
    if ns < 0 {
        return 0xFFFF_FFFF
    }
    var ms := ns / 1_000_000
    if ns % 1_000_000 != 0 {
        ms += 1
    }
    return if ms >= 0xFFFF_FFFE { 0xFFFF_FFFE } else { Trunc[u32](ms) }
}

/// ThreadInterrupt ends a blocking synchronous call of thread (the id
/// ThreadStart returned) with CancelSynchronousIo: the call fails with
/// ERROR_OPERATION_ABORTED, Canceled.
/// A thread with no such call in progress (ERROR_NOT_FOUND: the call has
/// not started to block, or has returned), and a thread whose entry is not
/// running (not yet started, or ended), is interrupted by nothing and
/// answers true; the caller re-sends (the early window), and so does a
/// ThreadStartJoin thread (it holds no handle of its own). false only when
/// the thread's handle cannot be cancelled. The handle is read from the
/// thread's entry (MadeEnter), counted in its users while in use, so the
/// thread does not close it meanwhile.
/// O(MadeSlots) loads, one system call; allocates nothing.
export ThreadInterrupt(thread: uint): bool {
    if thread == 0 || thread > 0xFFFF_FFFF {
        return true
    }
    id := Trunc[u32](thread)
    if id == MadeClaiming {
        return true
    }
    for k in 0..MadeSlots {
        // Edge: seq_cst; the Add, then the second Load of the id, against
        // MadeLeave's Store of MadeClaiming, then its Load of users: the
        // entry stays this thread's, and its handle open, until users is 0.
        if MadeWord(k).Load() == id {
            _ = MadeUsers(k).Add(1)
            var ok := true
            if MadeWord(k).Load() == id {
                _ = TestPoint(15)
                h := Trunc[uint](MadeHandle(k).Load())
                if h != 0 {
                    unsafe "a kernel32 call that passes no memory, only values and handles" {
                        ok = CancelSynchronousIo(h) != 0 || GetLastError() == 1168
                    }
                }
            }
            _ = MadeUsers(k).Add(0xFFFF_FFFF)
            return ok
        }
    }
    return true
}
