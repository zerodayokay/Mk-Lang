// Why: programs need a few runtime facts and controls (carriers, stacks,
// blocking calls, wakers, dedicated threads) without reaching into the
// private std.rt, std.sys and std.task.
//
// What: Processors, Carriers, StackBounds, StackRemaining, ExternalStack,
// EnterExternalStack, WithExternalStack, RootScope, Root, StackSize.Bytes,
// Blocking, Waker, PanicInfo, Dedicated, Thread, TryThread and Joined. AddFaultFilter
// is in fault.mk, ForeignIo in foreign.mk, Cycles in cycles.mk and
// WriteDump in dump.mk.
//
// How: thin public doors over the private modules; Dedicated and Thread
// run on std.task's pinned carriers. There is no thread-local storage:
// tasks move between threads and the runtime finds the current task from
// the stack pointer, so a program passes its context explicitly.

import std.core
import std.raw
import std.rt
import std.sys
import std.task

/// The number of processors the OS reports this process may run on. O(1)
/// after the first call's system call; allocates nothing.
export Processors(): int {
    return sys.CpuCount()
}

/// The number of carrier threads in use: MK_CARRIERS, a library's start
/// option, or the processor count; 1 in a program with no task. O(1);
/// allocates nothing.
export Carriers(): int {
    return task.CarriersInUse()
}

/// The running task's usable stack, [lo, hi). lo is above the guard page
/// and, on Windows, above the reserve the overflow report keeps; the
/// task's frames grow down from hi. On a stack that is no task's, such as
/// a carrier's system stack or the main thread with no task, it is that
/// thread's stack with its guard area left out. Where the OS gives no
/// bounds (Linux's main thread), they are the ones start-up recorded for
/// that stack. It is (0, 0) when no bounds are known: Linux's main thread
/// before start-up records them, and a foreign thread. O(1) on a task: a
/// few compares; off a task, one system call and at most 256 loads;
/// allocates nothing.
export StackBounds(): (lo: uint, hi: uint) {
    sp := rt.StackPointer()
    slot := rt.CurrentSlot()
    if !raw.IsNull(slot) {
        if rt.SlotTop(sp) != 0 {
            hi := raw.Addr(slot)
            top := hi + Trunc[uint](rt.HeaderBytes)
            lo := rt.SlotBase(top) + Trunc[uint](rt.GuardBytes()) + task.SlotGuarantee()
            return (lo, hi)
        }
        ext := rt.ExternalStackAt(slot, sp)
        if ext.active {
            return (lo: ext.lo, hi: ext.hi)
        }
    }
    var b := sys.ThreadStackBounds()
    if b.lo == 0 && b.hi == 0 {
        b = rt.SysStackAt(sp)
        if b.lo == 0 && b.hi == 0 {
            return (lo: 0, hi: 0)
        }
    }
    if sp < b.lo || sp >= b.hi {
        return (lo: 0, hi: 0)
    }
    return (lo: b.lo + task.CarrierGuarantee(), hi: b.hi)
}

/// The bytes left on the running stack above its usable low bound: the
/// stack pointer less StackBounds' lo, or 0 when the stack is at or past
/// it or has no known bounds. It is a handful of instructions on a task,
/// so an interpreter may call it on every call and fail with its own error
/// before the guard page. O(1); allocates nothing.
export StackRemaining(): uint {
    sp := rt.StackPointer()
    b := StackBounds()
    if b.lo == 0 || sp <= b.lo {
        return 0
    }
    return sp - b.lo
}

// BlockingRec is one Blocking call's state address and function, in the
// caller's frame until the pool job ends (the task waits for it). The state
// stays in the caller's parameter until the job runs (as Chan.Send's x
// stays in its frame until a receiver takes it).
struct BlockingRec[T] {
    state: *T
    f: fn(T): T
}

// BlockingJob runs on a pool thread: it moves the state out of the caller's
// parameter, calls f and moves the result back in its place. op.buf holds
// the record's address.
BlockingJob[T](op: *sys.Op) {
    unsafe "op.buf is the BlockingRec of the Blocking call that waits for this job, live in its frame until the job returns; the state's bits are moved out and a value moved back in before that frame reads them again" {
        rec := raw.PtrCast[u8, BlockingRec[T]]((*op).buf)
        p := (*rec).state
        f := (*rec).f
        raw.Write(p, f(raw.Read(p)))
    }
}

/// Runs f(state) on the blocking pool, off the carriers, and returns its
/// result. Use it for a foreign call that blocks a thread, such as a C
/// library's wait or a raw system call, so that no carrier is held.
///
/// Fails with Canceled when io's scope is cancelled, or becomes cancelled
/// while the job waits in the pool's queue: the job is taken out unrun and
/// the caller still owns state, as a failed Chan.Send leaves the value
/// with the sender. On success state is consumed. Once f has started it
/// runs to its end and its result is returned, cancelled or not: a foreign
/// blocking call cannot be stopped from outside, so this is the one wait
/// a deadline cannot cut.
///
/// Off a task, or on an Io that is not the runtime's own (a Sim's), f runs
/// on the calling thread. The pool is shared with std's own blocking work:
/// 64 threads plus the wait jobs, 1,024 threads in all, each on an 8 MiB
/// stack. O(1) besides f: one queue append and one park; allocates nothing on
/// the heap.
export Blocking[T: Send](io: Io, state: T, f: fn(T): T): Canceled!T {
    try io.Sleep(core.DurationOf(0))
    if !core.IsNative(io) || raw.IsNull(rt.CurrentSlot()) {
        return f(state)
    }
    var op := sys.NewOp(0, 0)
    var rec := BlockingRec[T](state: raw.Null[T](), f)
    unsafe "rec and state outlive the job: BlockingWhole parks this task until the job has returned, or takes it out of the queue unrun; when not canceled state holds f's moved result and state's original parameter bits are forgotten" {
        rec.state = raw.Of(&state)
        op.buf = raw.PtrCast[BlockingRec[T], u8](raw.OfMut(mut rec))
        e := task.BlockingWhole(BlockingJob[T], raw.OfMut(mut op), task.Cancellable(io))
        if e != core.SysErr.Canceled {
            out := raw.Read(rec.state)
            raw.Forget(state)
            return out
        }
    }
    fail Canceled
}

/// A stop token passed to BlockingStop's callback f so a long-running
/// foreign or blocking loop can observe cancellation or deadline expiry.
export struct Stop {
    word: uint
}

/// Reports whether the enclosing BlockingStop call's scope was cancelled or
/// expired. Safe to call from the pool thread running f. O(1): one atomic
/// load; allocates nothing.
export Stop.Stopped(&self): bool {
    return task.StopFired(self.word)
}

// StopRec holds BlockingStop's return slot and callback on the caller's stack.
struct StopRec[T] {
    out: *?T
    f: fn(&Stop): T
}

// StopJob runs on a pool thread for BlockingStop.
StopJob[T](op: *sys.Op) {
    unsafe "op.buf is the live StopRec in BlockingStop's frame, and op.cancel outlives the call" {
        rec := raw.PtrCast[u8, StopRec[T]]((*op).buf)
        var stop := Stop(word: task.OpCancelWord(op))
        f := (*rec).f
        raw.Write((*rec).out, some(f(&stop)))
    }
}

/// Runs f(&stop) on the blocking pool, off the carriers, and returns its
/// result. Unlike Blocking, while f runs on the pool, stop.Stopped() turns true
/// and the pool thread is interrupted if io's scope is cancelled or expires,
/// letting cooperative foreign code finish early and return.
///
/// Fails with Canceled when io's scope is cancelled before f runs (at entry or
/// while queued). Once f starts, it runs to completion and returns its result.
/// Off a task or on a non-native Io, f runs on the calling thread with a Stop
/// whose Stopped() is false. The pool threads use 8 MiB stacks. O(1) besides f:
/// one queue append and one park; allocates nothing on the heap.
export BlockingStop[T: Send](io: Io, f: fn(&Stop): T): Canceled!T from io {
    try io.Sleep(core.DurationOf(0))
    if !core.IsNative(io) || raw.IsNull(rt.CurrentSlot()) {
        var stop := Stop(word: 0)
        return f(&stop)
    }
    var op := sys.NewOp(0, 0)
    var out: ?T = none
    var rec := StopRec[T](out: raw.Null[?T](), f)
    unsafe "rec and out outlive the job: task.Blocking parks this task until the job returns or takes it out unrun" {
        rec.out = raw.OfMut(mut out)
        op.buf = raw.PtrCast[StopRec[T], u8](raw.OfMut(mut rec))
        // Task.Blocking returns Canceled only when StopJob never ran, leaving out == none.
        _ = task.Blocking(StopJob[T], raw.OfMut(mut op), task.Cancellable(io))
    }
    res := out else fail Canceled
    return res
}

/// Yields the calling task to the scheduler if its carrier's cooperative-yield
/// flag is set, runnable sibling tasks are waiting, a timer is due, or poller
/// work waits with no idle carrier. Fails with Canceled when io's scope is
/// cancelled. Off a task stack or on a non-native Io it checks cancellation
/// and returns without switching. O(1) when no yield is needed; allocates
/// nothing.
export YieldIfNeeded(io: Io): Canceled!void {
    try io.Sleep(core.DurationOf(0))
    if !core.IsNative(io) || raw.IsNull(rt.CurrentSlot()) {
        return
    }
    if task.YieldIfNeeded() {
        try io.Yield()
    }
}

/// Event bit for runtime.Ready: fd is readable (or at end of stream / error).
export const ReadyRead: u32 = core.IoReadyRead
/// Event bit for runtime.Ready: fd is writable (or in error).
export const ReadyWrite: u32 = core.IoReadyWrite

/// Waits on the task poller (Linux io_uring/epoll, macOS kqueue) until the OS
/// file descriptor fd is ready for any event in events (ReadyRead, ReadyWrite,
/// or ReadyRead | ReadyWrite), consuming no data. Returns the ready event bits.
///
/// Fails with Canceled when io's scope is cancelled before or during the wait,
/// Unsupported on Windows/Nutshell, on a non-native Io, or for an unsupported
/// event mask or descriptor, and OsError on OS failure. Off a task stack,
/// waiting is panic 16. O(1) system calls besides the wait; allocates nothing.
export Ready(io: Io, fd: uint, events: u32): Canceled|Error!u32 {
    try io.Sleep(core.DurationOf(0))
    if (Target.os != Os.Linux && Target.os != Os.Macos) || !core.IsNative(io) {
        fail Unsupported
    }
    if events == 0 || (events & ~(ReadyRead | ReadyWrite)) != 0 {
        fail Unsupported
    }
    r := rt.ReadyFd(io, fd, events)
    match r.err {
        .None { return Trunc[u32](r.value) }
        .Canceled { fail Canceled }
        .Unsupported { fail Unsupported }
        _ { fail OsError(code: r.os) }
    }
}

/// A wake that a task waits for and any thread may give, a foreign one
/// included. It is one word, so it may live in a `var` global or in memory
/// a C library holds a pointer to. A Wake before the Wait is kept: the
/// next Wait returns at once and consumes it.
export struct Waker {
    word: raw.Atomic[u32]
}

/// A Waker with no wake pending. O(1); allocates nothing.
export Waker.New(): Waker {
    return Waker(word: raw.Atomic[u32].New(0))
}

/// Waits until a Wake, then consumes it; returns at once when one is
/// pending. It may return early, as a wait on an atomic word does, so the
/// caller rechecks what it waits for. Fails with Canceled when io's scope
/// is or becomes cancelled. Off a task it is panic 16. O(1) besides the
/// wait; allocates nothing.
export Waker.Wait(&self, io: Io): Canceled!void {
    // Edge: seq_cst; the Swap takes a Wake's Store of 1 (and what the
    // waker wrote before it) or leaves the word 0 for the wait to compare.
    if self.word.Swap(0) == 1 {
        return
    }
    w := raw.Addr(raw.Of(&self.word))
    z: u32 = 0
    if core.IoWaitWord(io, w, raw.Addr(raw.Of(&z))) {
        fail Canceled
    }
    // Edge: seq_cst; consumes the wake that ended the wait, if any.
    _ = self.word.Swap(0)
}

/// Gives the wake: wakes the task waiting on it, or keeps the wake for the
/// next Wait. It may be called from any thread, a foreign one included,
/// and needs no Io. O(1); allocates nothing.
export Waker.Wake(&self) {
    // Edge: seq_cst; the Store publishes the waker's writes to the Swap of
    // the Wait it ends, and comes before IoWakeWord's fence and wakes.
    self.word.Store(1)
    core.IoWakeWord(raw.Addr(raw.Of(&self.word)), true)
}

/// An Io whose tasks run on one carrier thread of their own, which never
/// steals work and is never stolen from. Use it for code that needs one OS
/// thread, such as a library bound to the thread that started it. Every
/// task spawned from a scope opened from this Io runs there, and so do
/// their tasks. It runs until the library stops or the process exits.
/// The carrier fires its tasks' sleeps; the shared carriers collect their
/// I/O completions. The Io's own operations run as io's do, on the
/// calling task.
///
/// A NoCancel copy of it is dedicated too, and io's own cancellation mask
/// is kept. A Sim's or another non-native Io is returned as it is, since a
/// Sim runs one task at a time already. A wrapping Io over a dedicated one,
/// such as std.sim's Recorder, is not dedicated: its scopes spawn on the
/// shared carriers. On Windows the carrier's thread handle stays open
/// until library stop or exit, so a handle check around the call counts it.
///
/// Panics (code 8) when all 256 carrier records are in use, or when the
/// OS refuses the thread. Past the free records above the carrier count,
/// each call lowers by one the count of shared carriers not yet started.
/// O(1) system calls; reserves an 8 MiB system stack and commits the
/// carrier's record.
export Dedicated(io: Io): Io {
    return task.PinDedicated(io)
}

/// A running Thread. It is linear, so it is always joined with Join.
export linear struct Joined {
    i: int
}

/// Runs f on a new carrier of its own, whose thread runs nothing else. f
/// gets a full Io pinned to that carrier, as Dedicated's is, on a task
/// with a 16 MiB stack, as Main has. The carrier ends once f and every task
/// spawned on it have ended. f runs outside io's scopes: a cancel of the
/// caller's scope does not reach it, only Join. A library cannot stop
/// until Join succeeds, even if the worker has already returned.
///
/// With a Sim's or another non-native Io, f runs on the calling task, with
/// io, before Thread returns, as Blocking's f does; so it does with a
/// wrapping Io over a dedicated one, such as std.sim's Recorder.
///
/// Panics (code 8) when all 256 carrier records are in use or the OS
/// refuses the thread. A spawn through f's Io after the carrier ended
/// panics (code 8). O(1) system calls; takes a 16 MiB task slot, waiting
/// for one as a spawn does, and reserves an 8 MiB system stack.
export Thread(io: Io, f: fn(Io)): Joined {
    if !core.IsNative(io) {
        f(io)
        return Joined(i: -1)
    }
    return Joined(i: task.PinThread(f))
}

/// No carrier record, task slot or OS thread was available for TryThread.
export error ThreadUnavailable

/// Starts a worker with the same pinning, cancellation and join rules as
/// Thread. On native Io it tries once for a task slot. If a carrier record,
/// slot or OS thread is unavailable, fails with ThreadUnavailable. In that
/// case f did not run and there is nothing to join. On a non-native Io it
/// runs f inline and returns a handle that must still be joined.
/// O(1) system calls. A native worker takes a 16 MiB task slot and reserves
/// an 8 MiB system stack.
export TryThread(io: Io, f: fn(Io)): ThreadUnavailable!Joined {
    if !core.IsNative(io) {
        f(io)
        return Joined(i: -1)
    }
    i := task.TryPinThread(f) else fail ThreadUnavailable
    return Joined(i)
}

/// Waits until the Thread's carrier has ended, then joins its thread and
/// frees its record. The OS join runs on the blocking pool, so no carrier
/// is blocked.
///
/// Fails with Canceled when io's scope is or becomes cancelled, or its
/// deadline passes, while it waits. The Joined then stays the caller's, as
/// a failed Chan.Send leaves the value with the sender, to Join again, for
/// instance from a NoCancel Io. Off a task it is panic 16. O(1) besides
/// the wait; allocates nothing.
export Joined.Join(self, io: Io): Canceled!void {
    if self.i >= 0 {
        w := task.PinDone(self.i)
        for !task.PinIsDone(self.i) {
            z: u32 = 0
            if core.IoWaitWord(io, w, raw.Addr(raw.Of(&z))) {
                fail Canceled
            }
        }
    }
    Joined(i) := self
    if i >= 0 {
        task.PinJoin(i)
    }
}

/// What a panic hook receives: the panic code (see the panic code table
/// in the std.runtime docs), the message, and the source position of the
/// panicking code. Only C ABI values cross, so a hook may be written in C.
export struct PanicInfo {
    /// The panic code.
    export code: u32
    /// The panic's message.
    export message: str
    /// The source file of the panicking code.
    export file: str
    /// The line of the panicking code.
    export line: int
    /// The column of the panicking code.
    export column: int
}

/// ExternalStack is the linear guard returned by EnterExternalStack;
/// Leave (typically via `defer ext.Leave()`) restores the task's
/// prior stack registration.
export linear struct ExternalStack {
    slot: uint
    prev_lo: uint
    prev_hi: uint
    prev_active: bool
}

/// Registers a custom JIT, Wasm, or fiber stack [lo, hi) for the running
/// task so `export extern` callbacks invoked while the stack pointer runs
/// there resolve the active carrier and task directly instead of spawning
/// a rogue task. Pass lo: 0 and hi: 0 if the stack bounds are unknown;
/// StackBounds then returns (0, 0) while executing on that stack. Nestable
/// in LIFO order. Panics (code 8) when non-zero bounds satisfy lo >= hi or
/// only one bound is zero.
/// O(1) expected; allocates nothing.
export EnterExternalStack(lo: uint, hi: uint): ExternalStack {
    if (lo != 0 || hi != 0) && (lo == 0 || hi == 0 || lo >= hi) {
        raw.Fail(8, "runtime.EnterExternalStack: invalid stack bounds")
    }
    slot := rt.CurrentSlot()
    if raw.IsNull(slot) {
        return ExternalStack(..zero)
    }
    prev := rt.PushExternalStack(slot, lo, hi)
    return ExternalStack(
        slot: raw.Addr(slot),
        prev_lo: prev.lo,
        prev_hi: prev.hi,
        prev_active: prev.active,
    )
}

/// Ends this external stack registration and restores any enclosing
/// registration in LIFO order.
/// O(1) expected; allocates nothing.
export ExternalStack.Leave(self) {
    ExternalStack(slot: s, prev_lo: lo, prev_hi: hi, prev_active: active) := self
    if s != 0 {
        rt.PopExternalStack(s, lo, hi, active)
    }
}

/// Runs body with [lo, hi) registered as the task's custom external stack
/// and guarantees Leave on exit.
/// O(1) registration overhead; allocates nothing.
export WithExternalStack(lo: uint, hi: uint, const body: fn()) {
    var ext := EnterExternalStack(lo, hi)
    defer ext.Leave()
    body()
}

/// Returns a monotonic timestamp in nanoseconds from an arbitrary epoch
/// without requiring an `Io` capability. Safe to call from tasks, foreign
/// threads, and signal/fault contexts. O(1); allocates nothing.
export MonotonicNanos(): u64 {
    ns := sys.Now()
    return if ns <= 0 { 0 } else { Trunc[u64](ns) }
}

/// Returns the calling OS thread's identifier. O(1); allocates nothing.
export ThreadId(): u64 {
    return sys.ThreadId()
}

struct ForeignThreadBox[T: Share] {
    entry: fn(&T)
    arg: *T
}

ForeignThreadTrampoline[T: Share](p: *u8) {
    unsafe "p points to a live ForeignThreadBox[T] on WithForeignThread's stack frame until ThreadJoin returns" {
        b := raw.PtrCast[u8, ForeignThreadBox[T]](p)
        f := (*b).entry
        a := (*b).arg
        f(&*a)
    }
}

/// Runs `foreign_entry(arg)` on a fresh OS thread outside the Mk task
/// scheduler concurrently with `local_body(arg, ctx)` on the calling thread,
/// joining the OS thread before returning. Returns `false` if the OS refused
/// to create the thread (in which case `local_body` is not called).
export WithForeignThread[T: Share, C: Plain](
    arg: &T,
    ctx: C,
    foreign_entry: fn(&T),
    local_body: fn(&T, C),
): bool {
    var box := ForeignThreadBox[T](entry: foreign_entry, arg: raw.Of(arg))
    var h: i64 = 0
    unsafe "box lives on this frame until sys.ThreadJoin returns" {
        r := sys.ThreadStartJoin(
            ForeignThreadTrampoline[T],
            raw.PtrCast[ForeignThreadBox[T], u8](raw.OfMut(mut box)),
            1_048_576,
        )
        if r.err != core.SysErr.None {
            _ = ctx
            return false
        }
        h = r.value
    }
    local_body(arg, ctx)
    sys.ThreadJoin(h)
    return true
}
