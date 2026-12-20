// Why: an Mk library linked into a C host has no Main; its runtime must
// start and stop on the host's terms, and a function the host calls must
// still be able to wait, sleep and do I/O.
//
// What: the library runtime (MkLibStart, MkLibStop, StartLibrary,
// StopLibrary), the export thunk's test FromCNeeded, RunFromC and its
// semaphore pool (TakeSem, GiveSem), CurrentIo and LibraryHeap.
//
// How: a library's runtime starts on the first call from C, or earlier through
// its <name>_mk_start (MkLibStart): the process steps of Start except the
// arguments, then carrier 0 on a thread of its own (the host keeps its
// threads). An explicit count starts the whole group before admission.
// With the processor default extra carriers start on demand. A call from C
// off a task (codegen's export thunk, exports.go:
// FromCNeeded, then RunFromC) runs the function as a new task of the
// runtime while the calling thread waits on a semaphore, so the function
// may wait, sleep and do I/O; on a task, or on a carrier's system stack
// (inside a task's own extern call, which does not run the callback as a
// task), the thunk calls it directly. <name>_mk_stop (MkLibStop) ends every
// carrier's loop and every pool thread, joins the carriers and removes the
// fault handler; a restart in the same process is not supported, as
// unloading is not, so a call after the stop is panic 16.

import std.core
import std.raw
import std.rt
import std.sys

// The library runtime's states (LibWords.state).
const LibNone: u32 = 0
const LibStarting: u32 = 1
const LibRunning: u32 = 2
const LibStopping: u32 = 3
const LibStopped: u32 = 4

// LibWords: the state, calls from C in flight and unjoined Thread handles,
// start options, carrier 0's thread (ThreadStartJoin's value),
// the semaphore pool's lock, records and free stack.
struct LibWords {
    state: raw.Atomic[u32]
    calls: raw.Atomic[u32]
    carriers: raw.Atomic[u32]
    stack: raw.Atomic[u64]
    c0: raw.Atomic[u64]
    ready: raw.Atomic[u32]
    semlock: raw.Atomic[u32]
    sems: raw.Atomic[u64]
    nfree: raw.Atomic[u32]
    nmade: raw.Atomic[u32]
}

var Lib: LibWords = Zero[LibWords]()

// SemPool is the semaphores RunFromC's callers wait on, made once each and
// reused (a Windows semaphore is a handle): free holds the indices of the
// free ones.
const SemPool: int = 256

struct SemRecs {
    sem: [256]sys.Sem
    free: [256]u32
}

/// MkLibStart is <name>_mk_start's body (the support pack's entry of a
/// library calls it with the options' fields): it starts the runtime with
/// carriers carriers (0: the executable's default, MK_CARRIERS or the
/// processor count) and stack_reserve bytes of system stack per carrier
/// (0: 8 MiB; at least MinStackReserve, at most 1 GiB), and answers 0; 1
/// when it was started already with other options; 2 after a stop (a
/// restart is cut). Safe from any thread: one caller starts it, the others
/// wait for it, and a caller that finds a stop in progress waits for its
/// end (a refused stop leaves the runtime running). A positive value of
/// carriers or MK_CARRIERS starts the threads up front, capped at 256.
/// O(carriers) system calls besides the start's mappings.
export extern MkLibStart(carriers: u32, stack_reserve: u64): i32 {
    for {
        // Edge: the state's stores (here, MkLibStop, Start) publish every
        // start or stop step before them.
        s := Lib.state.Load()
        if s == LibRunning {
            // Edge: stored before the state's Store(LibRunning), read after
            // its Load above.
            if (carriers == 0 && stack_reserve == 0) || (carriers == Lib.carriers.Load() && stack_reserve == Lib.stack.Load()) {
                return 0
            }
            return 1
        }
        if s == LibStopped {
            return 2
        }
        // Edge: the compare-and-swap admits one starter; the others yield
        // until its Store(LibRunning), after every start step.
        if s == LibNone && Lib.state.Cas(LibNone, LibStarting) {
            // Edge: before the state's Store(LibRunning), which publishes them.
            Lib.carriers.Store(carriers)
            Lib.stack.Store(stack_reserve)
            StartLibrary(carriers, stack_reserve)
            Lib.state.Store(LibRunning)
            return 0
        }
        sys.ThreadYield()
    }
}

/// MkLibStop is <name>_mk_stop's body: legal when no call into the library
/// is running and all Thread handles have been joined. It ends and joins
/// the shared and Dedicated carriers, ends the pool's threads and removes
/// the fault handler. Returns 1 while busy, otherwise 0. A stop before
/// any start leaves the runtime free to start. A second stop answers 0.
/// After a stop a call is panic 16 and a restart is cut; a call that
/// arrives during a stop waits for its end, so a refused stop panics
/// nothing. O(carriers) system calls; frees nothing of the
/// heap or the slot regions, which stay reserved until the process ends.
export extern MkLibStop(): i32 {
    // Edge: as MkLibStart's loads of the state.
    s := Lib.state.Load()
    if s == LibNone || s == LibStopped {
        return 0
    }
    // Edge: the compare-and-swap orders the stop after every start step.
    if !Lib.state.Cas(LibRunning, LibStopping) {
        return 1
    }
    // Edge: a thunk raises calls before it reads the state (FromCNeeded),
    // so a call either waits for this stop or is counted here. PinThread
    // extends that count through each Thread handle's matching PinJoin.
    if Lib.calls.Load() != 0 {
        // Edge: the revert releases the calls waiting in FromCNeeded.
        Lib.state.Store(LibRunning)
        return 1
    }
    StopLibrary()
    // Edge: after every stop step; a waiting call then panics.
    Lib.state.Store(LibStopped)
    return 0
}

// MinStackReserve is the least carrier system stack a library's
// stack_reserve gives: a smaller one is raised to it, since a carrier runs
// the scheduler, user externs' C code and, on an overflow, its 32 KiB
// guarantee there (Linux maps exactly what it is given).
const MinStackReserve: u64 = 256 * 1024

// StartLibrary is Start for a library: Start's steps through the process
// streams and the native Io, without the arguments, on the calling (host)
// thread, then carrier 0's thread. It returns once TaskInit has finished
// and every requested carrier's join handle has been recorded.
StartLibrary(carriers: u32, stack_reserve: u64) {
    rt.GiveFuncTable()
    rt.LinkYieldHook()
    // The environment (a library skips argv only): a start stack with no
    // arguments on Linux, read from procfs; Windows reads the process's
    // block and needs none (sys.LibraryEnv).
    env := sys.LibraryEnv()
    if Target.os == Os.Linux && raw.IsNull(env) {
        rt.Fatal("cannot read the environment")
    }
    if !rt.Init(env) {
        rt.Fatal("cannot reserve task stacks")
    }
    (lo, hi) := sys.LibraryImage()
    rt.SetImage(lo, hi)
    sys.ExternFaultHook(InExtern)
    sys.FaultOwnerHook(OnMkStack)
    // Windows: tells a library's own stack overflows from the host's.
    sys.LibraryOwnerHook(OnMkStack)
    sys.FaultHook(rt.OnFault)
    rt.ProbeBuild()
    if !rt.RegionsInit(-1, false) {
        rt.Fatal("cannot reserve task stacks")
    }
    ChainRegister()
    rt.HeapInit()
    backend := sys.PollInit(EnvIs(env, "MK_IO", "epoll"))
    if backend == 0 {
        rt.Fatal("cannot start the event loop")
    }
    if !rt.DecodeEnv(env) {
        rt.Fatal("cannot read the environment")
    }
    unsafe "the RtState page, before any task exists" {
        p := rt.Proc()
        (*p).stdout = Stream(1, 8192)
        (*p).stderr = Stream(2, 8192)
        (*p).stdin = Stream(0, 65536)
    }
    rt.SetNativeIo(NativeIo())
    var stack := SystemStackSize
    if stack_reserve > 0 && stack_reserve <= 1 << 30 {
        stack = Trunc[int](if stack_reserve < MinStackReserve { MinStackReserve } else { stack_reserve })
    }
    // Edge: before carrier 0's thread starts, which orders it for every
    // carrier thread (CarrierStackBytes).
    LibStack.bytes.Store(Trunc[u64](stack))
    // boot.sp is the environment's start stack: TaskInit reads MK_CARRIERS
    // and the test settings from it, as an executable's from its own.
    var boot := Boot(sp: env, backend, lo: 0, hi: 0, want: int(carriers), lib: true)
    unsafe "boot lives in this frame until carrier 0 signals ready, after its last read" {
        r := sys.ThreadStartJoin(LibCarrier0, raw.PtrCast[Boot, u8](raw.Of(&boot)), stack)
        if r.err != core.SysErr.None {
            rt.Fatal("cannot start the scheduler's thread")
        }
        // Edge: read only by the stop, after the state's Store(LibRunning).
        Lib.c0.Store(Trunc[u64](r.value))
    }
    // Edge: LibCarrier0's Store after TaskInit and the carrier starts.
    for Lib.ready.Load() == 0 {
        sys.ThreadYield()
    }
}

// LibStackWords holds a library's carrier system stack size
// (MkLibStart's stack_reserve), 0 in an executable.
struct LibStackWords {
    bytes: raw.Atomic[u64]
}

var LibStack: LibStackWords = LibStackWords(bytes: raw.Atomic[u64].New(0))

// CarrierStackBytes is a carrier thread's system stack: a library's
// stack_reserve when it gave one, else SystemStackSize.
CarrierStackBytes(): int {
    // Edge: StartLibrary's store, before any carrier thread started.
    n := LibStack.bytes.Load()
    return if n == 0 { SystemStackSize } else { Trunc[int](n) }
}

// LibCarrier0 is a library's carrier 0 thread: the TaskState page (whose
// carrier 0 stack is this thread's, and whose lib flag is set before the
// page is published), then the loop, until the stop.
LibCarrier0(p: *u8) {
    unsafe "p is StartLibrary's Boot, alive until ready is published" {
        boot := raw.PtrCast[u8, Boot](p)
        TaskInit(boot)
        rt.BindCarrierThread(0)
        if (*boot).want > 0 || EnvInt((*boot).sp, "MK_CARRIERS") > 0 {
            st := TS()
            // Edge: TaskInit published want. No task may enter until
            // LibRunning, so this is the only starter. Transfer one
            // spinner count per new carrier, just as WakeOne does.
            for _ in 1..int((*st).want.Load()) {
                _ = (*st).nspinning.Add(1)
                StartCarrier()
            }
        }
    }
    // Edge: publish all the above to StartLibrary before it admits calls.
    Lib.ready.Store(1)
    Run(C0())
    CarrierEnd(C0())
}

// StopLibrary ends the loops and joins the threads (MkLibStop).
StopLibrary() {
    st := TS()
    unsafe "the TaskState page" {
        // Edge: before the wakes; an idle carrier reads it after PollWait
        // returns (FindRunnable), a pool thread after SemWait (PoolMain).
        (*st).stopping.Store(1)
        // Every started carrier ends: post wakes until all have counted
        // their end. A carrier still busy goes idle first (no call runs).
        // ncarriers may read want + 1 while a start past want gives its
        // claim back (StartCarrier), a carrier that never runs: clamped to
        // want, as KeptHandles does.
        // Edge: no call runs, so no carrier starts now; the loads read
        // each carrier's claim, and nexited each carrier's end.
        var n := (*st).ncarriers.Load()
        if n > (*st).want.Load() {
            n = (*st).want.Load()
        }
        for (*st).nexited.Load() < n {
            sys.PollWake()
            sys.ThreadYield()
        }
        for i in 1..int(n) {
            h := (*st).cthr[i]
            if h != 0 {
                sys.ThreadJoin(Trunc[i64](h))
            }
        }
        // Edge: StartLibrary's store, before the state's Store(LibRunning).
        sys.ThreadJoin(Trunc[i64](Lib.c0.Load()))
        StopDedicated(st)
        // The pool's threads: one post each, then their ends.
        rt.Lock(&(*st).plock)
        m := (*st).pthreads
        rt.Unlock(&(*st).plock)
        sys.SemPost(&(*st).psem, m)
        // Edge: each pool thread's Add after its last step (PoolMain).
        for (*st).pexited.Load() < m {
            sys.ThreadYield()
        }
    }
    MonitorStop()
    sys.FaultUnhook()
}

// StopDedicated ends library-owned pinned loops. No export or Thread handle
// remains that could claim a pin or start another task. Post even if the
// carrier has not entered SemWait yet. That way a carrier between PinFind's
// last check and its sleep cannot sleep through the stop.
StopDedicated(st: *TaskState) {
    unsafe "the published pin records live through every carrier join" {
        if raw.IsNull((*st).pins) {
            return
        }
        for i in 1..MaxCarriers {
            d := raw.Offset((*st).pins, i)
            // Edge: the final calls decrement follows each pin's creation.
            if (*d).kind.Load() == PinKindDedicated {
                sys.SemPost(&(*d).sem, 1)
                sys.ThreadJoin((*d).thread)
                PinRelease(CarrierAt(i))
            }
        }
    }
}

/// FromCNeeded is the export thunk's test (codegen exports.go): true
/// when the calling thread is off a task and off every carrier's system
/// stack, so the call runs as a task (RunFromC); false on a task, or inside
/// a task's own extern call (a carrier's system stack, where a callback
/// does not run as a task, so that call is direct and panic 16 stays for a
/// suspension in it). In a
/// library it starts the runtime on the first call (MkLibStart's defaults)
/// and counts the call, which RunFromC uncounts. A call that finds a stop
/// in progress waits for its end: a refused stop (a call runs) reverts the
/// state and the call goes on, and a call after a stop is panic 16.
/// O(1) besides the first start and a stop's wait: two
/// compares on the stack pointer.
export FromCNeeded(): bool {
    if !raw.IsNull(rt.CurrentSlot()) {
        return false
    }
    // Edge: as MkLibStop's: counted before the state is read, and kept
    // while a stop is in progress, so that stop either read this count
    // (and reverts) or read none and ends in LibStopped.
    _ = Lib.calls.Add(1)
    // Edge: as MkLibStart's loads of the state.
    var s := Lib.state.Load()
    for s == LibStopping {
        sys.ThreadYield()
        // Edge: MkLibStop's revert or its Store(LibStopped).
        s = Lib.state.Load()
    }
    if s != LibRunning && (s == LibStopped || MkLibStart(0, 0) == 2) {
        // Edge: the count given back; the process ends in the report.
        _ = Lib.calls.Add(0xFFFF_FFFF)
        rt.Report(
            rt.PanicSuspendInCallback,
            raw.Null[rt.Site](),
            rt.PanicText(rt.PanicSuspendInCallback),
            "a call after the library's stop",
        )
    }
    if rt.SysStackOf(rt.StackPointer()) >= 0 || !raw.IsNull(rt.ActiveCarrierSlot()) {
        // Edge: uncounted at once; this call is direct.
        _ = Lib.calls.Add(0xFFFF_FFFF)
        return false
    }
    return true
}

// FromCReq is one call from C: the thunk's entry and frame, and the
// semaphore record its caller waits on.
struct FromCReq {
    entry: fn(*u8)
    frame: *u8
    sem: int
}

/// RunFromC runs entry(frame) as a new task of the runtime, on a Default
/// slot with the native Io, and waits on the calling thread until it
/// returns; FromCNeeded counted the call, which this uncounts.
/// The task's stack class is Default; a call waits (yielding the thread)
/// while every slot is taken. O(1) besides the call itself: a task, a
/// ready from a foreign thread (the global queue and a carrier's wake)
/// and a semaphore post and wait.
export RunFromC(entry: fn(*u8), frame: *u8) {
    var req := FromCReq(entry, frame, sem: TakeSem())
    need := TopBytes + FrameReserve
    var h := rt.TakeSlot(rt.ClassDefault)
    if raw.IsNull(h) || !rt.GrowTop(h, need) {
        waiters := SlotWaiters(rt.ClassDefault)
        unsafe "the TaskState page Start mapped, which lives until exit; slot_waiters is atomic" {
            // Edge: publish Default slot demand before retrying TakeSlot so
            // busy carriers can flush their per-carrier caches.
            _ = (*waiters).Add(1)
        }
        for raw.IsNull(h) || !rt.GrowTop(h, need) {
            if !raw.IsNull(h) {
                rt.FreeSlot(h)
            }
            sys.ThreadYield()
            h = rt.TakeSlot(rt.ClassDefault)
        }
        unsafe "matching decrement for slot_waiters" {
            // Edge: withdraw this caller's demand once its slot can be used.
            _ = (*waiters).Add(0xFFFF_FFFF)
        }
    }
    t := Lay(h, rt.NextTaskId())
    unsafe "the fresh task, readied once; req lives in this frame until the task posted" {
        (*t).io = NativeIo()
        (*t).block = raw.PtrCast[FromCReq, u8](raw.Of(&req))
        Context1(t, h, raw.Addr(t) & ~Trunc[uint](15), FromCEntry)
        ReadyOn(raw.Null[Carrier](), t)
        for !sys.SemWait(SemAt(req.sem), -1) {
        }
    }
    GiveSem(req.sem)
    // Edge: after the task's post; MkLibStop reads 0 only when no call runs.
    _ = Lib.calls.Add(0xFFFF_FFFF)
}

// FromCEntry runs a call from C on its task: the thunk's entry, the
// caller's post, the task's end.
FromCEntry(p: *u8) {
    unsafe "p is this task's record; its block is RunFromC's request, alive until the post" {
        t := raw.PtrCast[u8, Task](p)
        FinishHandoff(t)
        req := raw.PtrCast[u8, FromCReq]((*t).block)
        f := (*req).entry
        f((*req).frame)
        sys.SemPost(SemAt((*req).sem), 1)
        SwitchOut(t, AfterFree, raw.Null[raw.Atomic[u32]]())
    }
    for {
        sys.ThreadYield()
    }
}

// Recs is the semaphore pool's records, made on first use.
Recs(): *SemRecs {
    // Edge: the records are written before the Cas publishes them.
    var a := Lib.sems.Load()
    if a == 0 {
        p := rt.HeapAlloc(SizeOf[SemRecs](), 64)
        if raw.IsNull(p) {
            rt.Fatal("cannot allocate the library's semaphores")
        }
        unsafe "p is a fresh block of SizeOf[SemRecs]() bytes" {
            r := raw.PtrCast[u8, SemRecs](p)
            for i in 0..SemPool {
                (*r).sem[i] = sys.NewSem()
            }
        }
        // Edge: the Cas publishes the records written above; a loser
        // reads the winner's address, written before its Cas.
        if Lib.sems.Cas(0, u64(raw.Addr(p))) {
            a = u64(raw.Addr(p))
        } else {
            a = Lib.sems.Load() // another thread's; this block is not freed (once)
        }
    }
    unsafe "the published records" {
        return raw.FromAddr[SemRecs](Trunc[uint](a))
    }
}

// TakeSem takes a free semaphore of the pool, made on its first use;
// with every one taken it yields until one is given back.
TakeSem(): int {
    r := Recs()
    for {
        rt.Lock(&Lib.semlock)
        unsafe "the pool's records, under its lock" {
            // Edge: none needed; nfree, nmade and the records change only
            // under semlock, whose Lock and Unlock order them.
            n := Lib.nfree.Load()
            if n > 0 {
                i := int((*r).free[int(n) - 1])
                Lib.nfree.Store(n - 1)
                rt.Unlock(&Lib.semlock)
                return i
            }
            // Edge: under semlock, as nfree's.
            m := Lib.nmade.Load()
            if int(m) < SemPool {
                Lib.nmade.Store(m + 1)
                rt.Unlock(&Lib.semlock)
                if !sys.SemInit(mut (*r).sem[int(m)]) {
                    rt.Fatal("cannot make a semaphore")
                }
                return int(m)
            }
        }
        rt.Unlock(&Lib.semlock)
        sys.ThreadYield()
    }
}

// GiveSem gives semaphore i back to the pool.
GiveSem(i: int) {
    r := Recs()
    rt.Lock(&Lib.semlock)
    unsafe "the pool's records, under its lock" {
        // Edge: under semlock, as TakeSem's.
        n := Lib.nfree.Load()
        (*r).free[int(n)] = Trunc[u32](i)
        Lib.nfree.Store(n + 1)
    }
    rt.Unlock(&Lib.semlock)
}

// SemAt is semaphore i of the pool.
SemAt(i: int): &sys.Sem {
    unsafe "the published records, which live until the process ends" {
        return &(*Recs()).sem[i]
    }
}

/// CurrentIo is the running task's Io, none off a task: runtime.TaskIo's
/// body, so a function called from C, which runs as a task, finds
/// the Io to wait, sleep and do I/O with. O(1); allocates nothing.
export CurrentIo(): ?Io {
    t := Current()
    if raw.IsNull(t) {
        return none
    }
    unsafe "the running task's own record" {
        return some((*t).io)
    }
}

/// LibraryHeap returns the process heap on a running library task, else
/// none. The scheduler page and heap both live until process exit. O(1).
export LibraryHeap(): ?&Heap {
    st := TS()
    if raw.IsNull(st) {
        return none
    }
    unsafe "TaskInit publishes this page once, and never frees it" {
        // Edge: LibRunning publishes start. StopLibrary commits to shutdown
        // by setting stopping only after the last call and join.
        return HeapForLibrary(Lib.state.Load(), (*st).lib, (*st).stopping.Load() != 0)
    }
}

// A stop may have closed admission while it checks the call count. A task
// already inside the library makes that stop fail and keeps its heap.
HeapForLibrary(state: u32, library: bool, stopping: bool): ?&Heap {
    if !library || stopping || (state != LibRunning && state != LibStopping) || raw.IsNull(Current()) {
        return none
    }
    return some(rt.ProcessHeap())
}
