// Why: carriers and pool threads are made by std itself, without libc, and
// the fault handler needs each thread's stack bounds and an alternate
// signal stack to report a stack overflow.
//
// What: ThreadStart (ThreadMain), ThreadInit, ThreadYield, StackWords (none
// on Linux), ThreadStackBounds, the stack table (StackTable, StackClaim,
// StackFree) and the table of ended threads (DeadPut, DeadSweep).
//
// How: threads by clone on a mapped stack with a guard page, joined through
// the cleared TID. Each thread records its bounds in a shared table of
// 32-byte entries, since Linux has no NT_TIB. A thread unmaps its own
// alternate signal stack when its entry returns; a detached thread cannot
// unmap the stack it runs on, so it lists itself in the dead table, and the
// next ThreadStart or ending thread unmaps the stacks of the listed threads
// the kernel has seen exit (their cleared TID). In system-libc mode
// ThreadStart hands the same mapping to pthread_create instead (pthread.mk).

import std.raw

// The clone flags: a thread in this process, joined
// through the cleared TID.
const CloneThread: uint = 0x100 | 0x200 | 0x400 | 0x800 | 0x10000 | 0x40000 | 0x100000 | 0x200000
const AltStackBytes: int = 65536
// MaxThreadStack is the largest stack ThreadStart takes (1 TiB, both
// targets): far above any stack std asks for, and far below the sizes at
// which the page rounding and the guard page would overflow.
const MaxThreadStack: int = 1 << 40

// ThreadRec sits at the top of a new thread's stack for the thread's life
// (48 bytes of the 64 ThreadStart keeps above the stack pointer). lo and hi
// are the stack ThreadStart mapped, for ThreadStackBounds and the unmap;
// ctid is 1 until the kernel clears it at the thread's exit.
struct ThreadRec {
    entry: fn(*u8)
    arg: *u8
    tid: u32
    ctid: u32
    lo: uint
    hi: uint
    // detached: 1 for ThreadStart's threads, whose ThreadMain lists the
    // thread in the dead table; 0 for ThreadStartJoin's, which ThreadJoin
    // unmaps.
    detached: uint
}

// The stack table (ThreadStackBounds, ThreadId; Linux has no TLS and no
// NT_TIB): one mapping of StackSlots entries of 32 bytes, made by the first
// ThreadStart (StackTable): the owner's tid at 0 (atomic, 0 free), lo at 8,
// hi at 16 and a sequence word at 24, odd while lo and hi change (tid.mk). A
// thread claims an entry in ThreadMain before its entry function runs and
// frees it when the function returns, so a reused tid never finds a stale
// entry. lo and hi are written atomically, and are 0 in a free entry, so
// ThreadId's cache can check another thread's record under the sequence.
struct StackState {
    page: raw.Atomic[u64]
    // One past the highest entry ever claimed: the claimed entries all lie below it (SlowThreadId's scan).
    high: raw.Atomic[u64]
}

var Stacks: StackState = StackState(page: raw.Atomic[u64].New(0), high: raw.Atomic[u64].New(0))

const StackSlots: int = 512
const StackTableBytes: int = 16384

/// ThreadStart maps stack bytes, rounded up to whole pages, plus a guard
/// page and clones onto it. value is the tid. stack is 1 to MaxThreadStack
/// bytes; anything else is refused with EINVAL (Other) before anything is
/// mapped, as on Windows. Used as given, the size would overflow stack +
/// a page (a panic) near int's largest value, 0 would put the ThreadRec in
/// the guard page, and a size that is not a multiple of 16 would misalign
/// the new thread's stack (StackArg).
/// O(1) system calls besides one sweep of the dead table (DeadSweep:
/// unmaps the stacks of ended threads); maps the thread's stack and its
/// guard page, unmapped after the thread has ended (by a later ThreadStart
/// or an ending thread); the first call also maps the stack table
/// (StackSlots entries), kept until exit.
export ThreadStart(entry: fn(*u8), arg: *u8, stack: int): OsResult {
    if stack <= 0 || stack > MaxThreadStack {
        return Fail(22)
    }
    DeadSweep()
    if LibcBuild() {
        // System-libc mode: glibc's pthread_create on a mapping
        // of its own (pthread.mk), so the thread has its own control block.
        // A constant of the build: a static bin holds no
        // PthreadStart, and a libc-mode bin no clone path.
        return PthreadStart(entry, arg, stack, false)
    }
    ps := PageSize()
    total := ThreadMapBytes(stack, ps)
    base := Reserve(total, ps)
    if raw.IsNull(base) {
        return FailWith(MapError(12))
    }
    unsafe "the mapping is this thread's stack for its whole life" {
        if !Commit(raw.Offset(base, ps), total - ps) {
            Release(base, total)
            return FailWith(MapError(12))
        }
        // The table exists before the thread does (a null table only
        // means ThreadStackBounds answers (0, 0) on that thread).
        _ = StackTable()
        top := raw.Offset(base, total - 64)
        rec := raw.PtrCast[u8, ThreadRec](top)
        raw.Write(rec, ThreadRec(entry, arg, tid: 0, ctid: 1, lo: raw.Addr(base) + Trunc[uint](ps),
            hi: raw.Addr(base) + Trunc[uint](total), detached: 1))
        r := Clone(CloneThread, top, raw.Of(&(*rec).tid), raw.Of(&(*rec).ctid), 0, ThreadMain, top)
        if IsErr(r) {
            Release(base, total)
            return Fail(i64(-r))
        }
        return Ok(i64(r))
    }
}

// ThreadMapBytes is the mapping ThreadStart and ThreadStartJoin make for a
// stack of stack bytes on pages of page bytes: one guard page, then the
// stack rounded up to whole pages. ThreadJoin unmaps it from the guard
// page, one page below the recorded lo.
ThreadMapBytes(stack: int, page: int): int {
    return PageRoundTo(stack, page) + page
}

// ThreadMain runs on the new thread's stack, below its ThreadRec. When the
// entry returns it unmaps its alternate stack, and a detached thread lists
// its record in the dead table (after a sweep of its own), whose sweeps
// unmap its stack once the kernel has cleared ctid. After DeadPut the
// thread touches nothing but its stack and registers on its way out
// (mk_clone's exit).
ThreadMain(p: *u8) {
    unsafe "p is the ThreadRec ThreadStart wrote" {
        rec := raw.PtrCast[u8, ThreadRec](p)
        alt := AltStackInit()
        e := StackClaim((*rec).lo, (*rec).hi)
        f := (*rec).entry
        f((*rec).arg)
        StackFree(e)
        AltStackFree(alt)
        if (*rec).detached != 0 {
            DeadSweep()
            DeadPut(raw.Addr(p))
        }
    }
}

// DeadSlots is how many ended threads the dead table lists at once: an
// ending thread sweeps before it lists itself, so the table holds only
// threads still on their way out, at most one per thread ending at once.
// A thread that finds the table full is not listed: its stack stays mapped.
const DeadSlots: int = 512
// DeadBusy marks a dead table word a sweep is examining (no record is at
// address 1).
const DeadBusy: u64 = 1

// Dead is the dead table: each word 0 (free), DeadBusy, or the address of
// an ended detached thread's record (its ThreadRec, or in system-libc mode
// its join record); only reached atomically (DeadWord).
var Dead: [512]u64 = [0; 512]

// DeadWord is word i of Dead as an atomic.
DeadWord(i: int): *raw.Atomic[u64] {
    unsafe "word i of the table, an aligned u64 only reached atomically" {
        return raw.PtrCast[u64, raw.Atomic[u64]](raw.Offset(raw.Of(&Dead[0]), i))
    }
}

// DeadPut lists rec, an ending detached thread's record, in a free word of
// the dead table; nothing when the table is full.
DeadPut(rec: uint) {
    unsafe "DeadWord's words" {
        for i in 0..DeadSlots {
            // Edge: seq_cst; the Cas from 0 hands the record to the sweeps.
            if (*DeadWord(i)).Load() == 0 && (*DeadWord(i)).Cas(0, u64(rec)) {
                return
            }
        }
    }
}

// DeadSweep unmaps what every listed thread the kernel has seen exit left:
// a sweep takes a word by a Cas to DeadBusy (so one sweep alone reads the
// record and unmaps it), frees it when DeadReap gave the mapping back,
// and puts the record back otherwise. O(DeadSlots) loads besides one
// munmap per ended thread; allocates nothing.
DeadSweep() {
    unsafe "DeadWord's words; a taken word's record is this sweep's alone" {
        for i in 0..DeadSlots {
            w := DeadWord(i)
            // Edge: seq_cst; the Cas to DeadBusy takes the record from
            // DeadPut's Cas, and the Store gives the word back.
            v := (*w).Load()
            if v > DeadBusy && (*w).Cas(v, DeadBusy) {
                (*w).Store(if DeadReap(Trunc[uint](v)) { 0 } else { v })
            }
        }
    }
}

// DeadReap unmaps the mapping of the listed record v when its thread has
// ended, and is whether it did: the clone path's ThreadRec once the kernel
// has cleared ctid (the thread runs no more on the stack), unmapped from its
// guard page; in system-libc mode PthreadReap.
DeadReap(v: uint): bool {
    if LibcBuild() {
        return PthreadReap(v)
    }
    unsafe "v is a listed ThreadRec, at the top of a mapping only this sweep unmaps" {
        rec := raw.FromAddr[ThreadRec](v)
        // Edge: the kernel's clear of ctid at the thread's exit comes after
        // the thread's last write, as in ThreadJoin.
        if (*raw.PtrCast[u32, raw.Atomic[u32]](raw.Of(&(*rec).ctid))).Load() != 0 {
            return false
        }
        lo := (*rec).lo - Trunc[uint](PageSize())
        hi := (*rec).hi
        Release(raw.FromAddr[u8](lo), Trunc[int](hi - lo))
    }
    return true
}

// StackTable is the stack table's first byte, mapped on first use; null
// when it cannot be mapped. Two first callers may both map one: the Cas
// from 0 publishes exactly one (its zeros were written by the kernel before
// the Cas, and every reader loads the address after it: sequentially
// consistent), and the loser unmaps its own.
StackTable(): *u8 {
    // Edge: the winner's Cas publishes the filled page; a Load that reads it
    // sees the page.
    var v := Stacks.page.Load()
    if v == 0 {
        p := Reserve(StackTableBytes, PageSize())
        if raw.IsNull(p) {
            return p
        }
        if !Commit(p, StackTableBytes) {
            Release(p, StackTableBytes)
            return raw.Null[u8]()
        }
        // Edge: the Cas from 0 publishes this page, filled above, to every
        // later Load.
        if Stacks.page.Cas(0, u64(raw.Addr(p))) {
            v = u64(raw.Addr(p))
        } else {
            Release(p, StackTableBytes)
            v = Stacks.page.Load()
        }
    }
    unsafe "the table mapping, never released once published" {
        return raw.FromAddr[u8](Trunc[uint](v))
    }
}

// StackTid is entry i's owner word.
StackTid(t: *u8, i: int): *raw.Atomic[u32] {
    unsafe "entry i of the table, 32-byte aligned" {
        return raw.PtrCast[u8, raw.Atomic[u32]](raw.Offset(t, i * 32))
    }
}

// StackClaim records [lo, hi) as the calling thread's stack and returns the
// entry, or -1 when the table is missing or full (ThreadStackBounds then
// answers (0, 0)). The Cas from 0 makes the entry this thread's alone; lo
// and hi are written after it and read only by this thread, so they need
// no edge.
StackClaim(lo: uint, hi: uint): int {
    pg := Stacks.page.Load()
    if pg == 0 {
        return -1
    }
    unsafe "the stack table page, published before any other thread starts, lives until exit" {
        t := raw.FromAddr[u8](Trunc[uint](pg))
        tid := Trunc[u32](ThreadId())
        for i in 0..StackSlots {
            if (*StackTid(t, i)).Load() == 0 && (*StackTid(t, i)).Cas(0, tid) {
                StackPublish(t, i, lo, hi)
                RaiseStackHigh(Trunc[u64](i + 1))
                return i
            }
        }
    }
    return -1
}

// RaiseStackHigh raises Stacks.high to at least n.
RaiseStackHigh(n: u64) {
    // Edge: monotonic high-water mark published after StackPublish; SlowThreadId acquires it.
    for {
        cur := Stacks.high.Load()
        if cur >= n || Stacks.high.Cas(cur, n) {
            return
        }
    }
}

// StackFree gives entry e back (the Store to 0 is ordered before any later
// claimant's Cas that takes it: sequentially consistent; that claimant
// writes lo and hi only after its Cas).
StackFree(e: int) {
    if e < 0 {
        return
    }
    unsafe "the stack table page, published before any other thread starts, lives until exit" {
        // Edge: the Cas that published the page, before any other thread
        // started.
        t := raw.FromAddr[u8](Trunc[uint](Stacks.page.Load()))
        StackClear(t, e)
        (*StackTid(t, e)).Store(0)
    }
}

/// ThreadInit gives the thread a 64 KiB alternate signal stack, where the
/// fault handler runs.
/// false when the stack cannot be mapped or installed; it is then unmapped.
/// O(1) system calls; maps the 64 KiB alternate signal stack, kept for the
/// thread's life (a thread ThreadStart made unmaps its own when its entry
/// returns; ThreadMain).
export ThreadInit(): bool {
    return AltStackInit() != 0
}

// AltStackInit is ThreadInit, giving the alternate stack's address, or 0
// when it could not be mapped or installed (then it is unmapped).
AltStackInit(): uint {
    p := Reserve(AltStackBytes, PageSize())
    if raw.IsNull(p) {
        return 0
    }
    var ss: [3]u64 = [0; 3]
    ss[0] = u64(raw.Addr(p))
    ss[2] = u64(AltStackBytes)
    unsafe "system call; ss is a stack_t" {
        if Commit(
            p,
            AltStackBytes,
        ) && !IsErr(Syscall(Nrs().sigaltstack, raw.Addr(raw.Data(&ss)), 0, 0, 0, 0, 0)) {
            return raw.Addr(p)
        }
    }
    Release(p, AltStackBytes)
    return 0
}

// SsDisable is SS_DISABLE, sigaltstack's flag that removes the stack.
const SsDisable: u64 = 2

// AltStackFree removes the calling thread's alternate stack alt
// (AltStackInit's address; nothing for 0) and unmaps it. A thread runs
// this only off that stack (sigaltstack refuses while on it, and the
// stack then stays mapped).
AltStackFree(alt: uint) {
    if alt == 0 {
        return
    }
    var ss: [3]u64 = [0; 3]
    ss[1] = SsDisable
    unsafe "system call; ss is a stack_t" {
        if IsErr(Syscall(Nrs().sigaltstack, raw.Addr(raw.Data(&ss)), 0, 0, 0, 0, 0)) {
            return
        }
        Release(raw.FromAddr[u8](alt), AltStackBytes)
    }
}

/// ThreadYield gives the CPU to another ready thread, if there is one.
/// O(1): one system call; allocates nothing.
export ThreadYield() {
    unsafe "a system call that passes no memory, only values and handles" {
        _ = Syscall(Nrs().sched_yield, 0, 0, 0, 0, 0, 0)
    }
}

/// StackWords is the thread's NT_TIB stack words (SysStack.tib); Linux
/// has no NT_TIB, so all four are 0.
/// O(1); allocates nothing.
export StackWords(): [4]u64 {
    return [0; 4]
}

// ThreadMade is whether the calling thread is Mk's: the main thread
// (Faults.main_tid, carrier 0's) or one ThreadStart made (its tid is in
// the stack table): the fault handler's ownership test (FaultOwned). A
// foreign thread answers false, and so does a thread made while the table
// was full. Async-signal-safe: one gettid and loads.
ThreadMade(): bool {
    tid := Trunc[u32](ThreadId())
    // Edge: stored at rt.Init on this thread when it is the main one.
    if tid == Faults.main_tid.Load() {
        return true
    }
    // Edge: as ThreadStackBounds' Load.
    pg := Stacks.page.Load()
    if pg == 0 {
        return false
    }
    unsafe "the published table; a matching owner word is this thread's own write" {
        t := raw.FromAddr[u8](Trunc[uint](pg))
        for i in 0..StackSlots {
            if (*StackTid(t, i)).Load() == tid {
                return true
            }
        }
    }
    return false
}

/// ThreadStackBounds is the calling thread's stack [lo, hi) when ThreadStart
/// made the thread: the mapping above its guard page (sys_lo, sys_hi).
/// (0, 0) on the main thread, on a foreign thread, and when the stack table
/// was full (more than 512 live threads) or could not be mapped.
/// O(StackSlots): one scan of the 512-entry table; allocates nothing.
export ThreadStackBounds(): (lo: uint, hi: uint) {
    // Edge: as StackTable's Load: the publishing Cas came after the page was
    // filled.
    pg := Stacks.page.Load()
    if pg == 0 {
        return (lo: 0, hi: 0)
    }
    unsafe "the published table; entry i's lo and hi are this thread's own writes" {
        t := raw.FromAddr[u8](Trunc[uint](pg))
        tid := Trunc[u32](ThreadId())
        for i in 0..StackSlots {
            if (*StackTid(t, i)).Load() == tid {
                return (
                    lo: Trunc[uint](Get64(t, i * 32 + 8)),
                    hi: Trunc[uint](Get64(t, i * 32 + 16)),
                )
            }
        }
    }
    return (lo: 0, hi: 0)
}
