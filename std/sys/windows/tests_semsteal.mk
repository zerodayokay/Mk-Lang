// Why: a post covers a sleeping SemWait with its compare-and-swap and
// releases the kernel semaphore after it. A timed wait whose time passes
// between the two sees the count at 0 and must take the release; but a
// second waiter's add may come after that Load and sleep on the kernel
// semaphore too, and the release may go to it. A timed-out waiter that then
// waits for a release with no bound waits for the next post, past its
// deadline.
//
// What: the block SemSteal, which builds that interleaving.
//
// How: the block is the poster, in its two halves. Once waiter A has
// counted itself (count -1) the block makes the compare-and-swap (-1 to
// 0) and holds the release back until A's deadline has passed and waiter B
// has started its SemWait. A must then give the release up to B and return
// false within SsBound; the block releases once, B takes it, and the count
// and the kernel semaphore are left empty. If A is still waiting after B
// has returned, the block releases once more so the run fails an Assert
// instead of hanging.

import std.core
import std.raw

// SsWaitA is waiter A's timeout; SsMargin, how long past A's deadline the
// block waits before it starts B, so A has loaded the covered count.
const SsWaitA: i64 = 300_000_000
const SsMargin: i64 = 300_000_000
// SsWaitB is waiter B's timeout, longer than the rest of the block.
const SsWaitB: i64 = 5_000_000_000
// SsBound is how long A may take to return once B has started.
const SsBound: i64 = 2_000_000_000
// SsPoll is the block's sleep between two looks at a flag.
const SsPoll: i64 = 1_000_000
// SsStack is each waiter thread's stack.
const SsStack: int = 65536
// SsNone, SsTrue and SsFalse: a waiter's result, not yet or what its
// SemWait returned.
const SsNone: u64 = 0
const SsTrue: u64 = 1
const SsFalse: u64 = 2

struct SsState {
    s: Sem
    // A's and B's results (SsNone until they return); bin is 1 once B is
    // about to call SemWait.
    a: raw.Atomic[u64]
    b: raw.Atomic[u64]
    bin: raw.Atomic[u64]
}

// SsResult is a SemWait's result as a flag value.
SsResult(ok: bool): u64 {
    return if ok { SsTrue } else { SsFalse }
}

// SsWaiterA waits with a timeout the block lets pass; arg is the block's
// SsState.
SsWaiterA(arg: *u8) {
    unsafe "arg is the block's SsState, in its frame until it joins this thread" {
        st := raw.PtrCast[u8, SsState](arg)
        (*st).a.Store(SsResult(SemWait(&(*st).s, SsWaitA)))
    }
}

// SsWaiterB is the later waiter, which must get the one release.
SsWaiterB(arg: *u8) {
    unsafe "arg is the block's SsState, in its frame until it joins this thread" {
        st := raw.PtrCast[u8, SsState](arg)
        (*st).bin.Store(1)
        (*st).b.Store(SsResult(SemWait(&(*st).s, SsWaitB)))
    }
}

// SsAwait polls f until it is not SsNone or deadline (by Now) passes; true
// when it was set in time.
SsAwait(f: &raw.Atomic[u64], deadline: i64): bool {
    for f.Load() == SsNone {
        if Now() > deadline {
            return false
        }
        SleepNanos(SsPoll)
    }
    return true
}

// SsRelease is the poster's second half: one release of the kernel
// semaphore.
SsRelease(s: &Sem) {
    unsafe "a kernel32 call that passes no memory, only values and handles" {
        _ = ReleaseSemaphore(s.h, 1, raw.Null[i32]())
    }
}

test "SemSteal a timed-out waiter a post covered gives its release up to a later waiter instead of waiting past its deadline" {
    var st := SsState(
        s: NewSem(),
        a: raw.Atomic[u64].New(SsNone),
        b: raw.Atomic[u64].New(SsNone),
        bin: raw.Atomic[u64].New(0),
    )
    Assert(SemInit(mut st.s))
    var arg := raw.Null[u8]()
    unsafe "st lives in this frame until both waiters are joined" {
        arg = raw.FromAddr[u8](raw.Addr(raw.Of(&st)))
    }
    start := Now()
    ta := ThreadStartJoin(SsWaiterA, arg, SsStack)
    Assert(ta.err == core.SysErr.None)
    // The poster's first half, once A is counted: A is covered. A block
    // starved past A's deadline fails Assert(covered) below.
    for st.s.count.Load() != -1 && Now() < start + SsWaitA {
        SleepNanos(SsPoll)
    }
    covered := st.s.count.Cas(-1, 0)
    // A's deadline passes; A loads the covered count, 0.
    for Now() < start + SsWaitA + SsMargin {
        SleepNanos(SsPoll)
    }
    tb := ThreadStartJoin(SsWaiterB, arg, SsStack)
    Assert(tb.err == core.SysErr.None)
    for st.bin.Load() == 0 {
        SleepNanos(SsPoll)
    }
    a_in_time := SsAwait(&st.a, Now() + SsBound)
    // The poster's second half: the release, which B must get.
    SsRelease(&st.s)
    b_done := SsAwait(&st.b, Now() + SsWaitB + SsBound)
    if !SsAwait(&st.a, Now()) {
        // A waited on and B took the release: free A with another.
        SsRelease(&st.s)
    }
    ThreadJoin(ta.value)
    ThreadJoin(tb.value)
    Assert(covered)
    Assert(a_in_time && st.a.Load() == SsFalse)
    Assert(b_done && st.b.Load() == SsTrue)
    // One post, one taker: no count and no release are left.
    Assert(st.s.count.Load() == 0)
    unsafe "a kernel32 call that passes no memory, only values and handles" {
        Assert(WaitForSingleObject(st.s.h, 0) == WaitTimeout)
        _ = CloseHandle(st.s.h)
    }
}
