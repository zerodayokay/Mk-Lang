// Why: a task that runs on an external stack (EnterExternalStack) is still a
// task. When it takes a channel's lock without an Io (TrySend, Close,
// ChanReady, ChanHasWatcher) and finds it contended, it must park as a task
// does: a spin keeps its carrier, and a lock handed to a waiter that only
// that carrier can run is then never released.
// What: test blocks where one task makes those calls from a switched custom
// stack while tasks, and threads that are no task, contend for the lock (the
// [env] tag runs them at one carrier, where a wrong spin never ends); a
// control that makes the same calls on the task's own stack; and Main, in no
// scope, making them from an external stack while threads keep the lock
// contended.
// How: CallOnCustomStack (tests_roots.mk) runs the calls on a heap stack
// registered with EnterExternalStack; OffChan with its thread and task
// bodies (tests_chan_offtask.mk) makes the contention. A wrong spin never
// ends at one carrier, and a wrong park is panic 16.

import std.atomic
import std.core
import std.raw
import std.rt
import std.sys

// ExtChanArg is what one call on the custom stack reads: the shared run and
// whether to close the channel after the other calls; open is written back:
// false when the TrySend found the channel closed.
struct ExtChanArg {
    c: *OffChan
    close: bool
    open: bool
}

// ExtChanOps runs on the custom stack: ChanReady, ChanHasWatcher and a
// TrySend, then Close twice when arg asks for it.
ExtChanOps(arg: uint) {
    unsafe "arg is the caller's ExtChanArg, live across the synchronous call; its run outlives the call" {
        x := raw.FromAddr[ExtChanArg](arg)
        c := (*x).c
        _ = core.ChanReady(&(*c).ch)
        _ = core.ChanHasWatcher(&(*c).ch)
        var open := true
        r := (*c).ch.TrySend(OffBigOf(1)) else {
            open = false
            none
        }
        if open && !r.IsSome() {
            _ = (*c).sent.FetchAdd(1, atomic.SeqCst)
        }
        (*x).open = open
        if (*x).close {
            (*c).ch.Close()
            (*c).ch.Close()
        }
    }
}

// ExtChanStack is a 64 KiB heap stack and the address of ExtChanOps, which
// ExtChanCall runs on it.
struct ExtChanStack {
    mem: *u8
    lo: uint
    hi: uint
    top: uint
    fn_addr: uint
}

ExtChanStackNew(): ExtChanStack {
    mem := rt.HeapAlloc(65536, 16)
    Assert(!raw.IsNull(mem))
    lo := raw.Addr(mem)
    hi := lo + 65536
    var f: fn(uint) = ExtChanOps
    var fn_addr: uint = 0
    unsafe "f is a non-capturing function pointer" {
        fn_addr = raw.Read(raw.PtrCast[fn(uint), uint](raw.Of(&f)))
    }
    return ExtChanStack(mem, lo, hi, top: hi & ~Trunc[uint](15), fn_addr)
}

ExtChanStackFree(s: ExtChanStack) {
    rt.HeapFree(s.mem, 65536, 16)
}

// ExtChanCall runs ExtChanOps over c, on the custom stack when onext is
// true, else on the caller's own; false when its TrySend found the channel
// closed.
ExtChanCall(s: &ExtChanStack, c: &OffChan, close: bool, onext: bool): bool {
    var arg := ExtChanArg(c: raw.Of(c), close, open: false)
    a := raw.Addr(raw.Of(&arg))
    if onext {
        CallOnCustomStack(s.top, s.fn_addr, a)
    } else {
        ExtChanOps(a)
    }
    return arg.open
}

// ExtChanTask makes rounds calls, the last one closing the channel when close
// is true, with its stack registered as external and a yield between calls.
ExtChanTask(io: Io, c: &OffChan, rounds: int, close: bool, onext: bool) {
    s := ExtChanStackNew()
    var ext := EnterExternalStack(s.lo, s.hi)
    for i in 0..rounds {
        // A close before the first task has started would leave nothing sent.
        for close && i == rounds - 1 && c.got.Load(atomic.SeqCst) == 0 {
            io.Yield() else {}
        }
        _ = ExtChanCall(&s, c, close && i == rounds - 1, onext)
        io.Yield() else {}
    }
    ext.Leave()
    ExtChanStackFree(s)
}

// ExtChanRun is OffChanRun with one more task, ExtChanTask; every value sent
// is received.
ExtChanRun(
    env: &System,
    cap: int,
    tasks: int,
    threads: int,
    rounds: int,
    ext_rounds: int,
    close: bool,
    onext: bool,
) {
    a := env.heap.Alloc()
    var c := OffChan(ch: core.Chan[OffBig].New(
        a,
        cap,
    ).Must(), rounds, sent: atomic.Atomic[i64].New(0),
        got: atomic.Atomic[i64].New(0))
    var hs: [4]i64 = [0; 4]
    unsafe "c outlives every thread: each is joined below, before c goes" {
        arg := raw.PtrCast[OffChan, u8](raw.OfMut(mut c))
        for t in 0..threads {
            r := sys.ThreadStartJoin(OffChanThread, arg, 1 << 20)
            Assert(r.err == core.SysErr.None)
            hs[t] = r.value
        }
    }
    scope s := env.io.Scope() {
        for _ in 0..tasks {
            s.go OffChanSend(env.io, &c)
            s.go OffChanRecv(env.io, &c)
        }
        s.go ExtChanTask(env.io, &c, ext_rounds, close, onext)
    }
    for t in 0..threads {
        _ = Blocking(env.io, hs[t], OffChanJoin) else {
            Assert(false)
            0
        }
    }
    for {
        _ = c.ch.Recv(env.io) else break
        _ = c.got.FetchAdd(1, atomic.SeqCst)
    }
    Assert(c.sent.Load(atomic.SeqCst) == c.got.Load(atomic.SeqCst))
    Assert(c.got.Load(atomic.SeqCst) > 0)
    OffChan(ch, ..) := c
    ch.Free(a)
}

// ExtChanArchOk: CallOnCustomStack switches stacks on x64 and arm64 only.
ExtChanArchOk(): bool {
    return Target.arch == Arch.X64 || Target.arch == Arch.Arm64
}

test "Chan lock taken from a task on an external stack, rendezvous, against tasks and two threads [env MK_CARRIERS=1]" (env: &System) {
    if ExtChanArchOk() {
        ExtChanRun(env, 0, 4, 2, 50_000, 50_000, false, true)
    }
}

test "Chan lock taken from a task on an external stack, buffered, against tasks and one thread [env MK_CARRIERS=1]" (env: &System) {
    if ExtChanArchOk() {
        ExtChanRun(env, 2, 4, 1, 50_000, 50_000, false, true)
    }
}

test "Chan lock taken from a task on an external stack that closes the channel, against tasks and two threads [env MK_CARRIERS=1]" (env: &System) {
    if ExtChanArchOk() {
        ExtChanRun(env, 0, 4, 2, 1_000_000, 20_000, true, true)
    }
}

test "Chan lock taken from a task on its own stack, rendezvous, against tasks and two threads [env MK_CARRIERS=1]" (env: &System) {
    if ExtChanArchOk() {
        ExtChanRun(env, 0, 4, 2, 50_000, 50_000, false, false)
    }
}

// ExtChanRecvN receives n values, or fewer when the channel closes.
ExtChanRecvN(io: Io, c: &OffChan, n: int) {
    for _ in 0..n {
        v := c.ch.Recv(io) else return
        Assert(v.w[0] == 1 && v.w[255] == 1)
        _ = c.got.FetchAdd(1, atomic.SeqCst)
    }
}

test "Chan lock taken by Main in no scope from an external stack, against two threads" (env: &System) {
    if !ExtChanArchOk() {
        return
    }
    a := env.heap.Alloc()
    // The threads' rounds never run out: they send until Main closes the
    // channel, so they contend for its lock through all of Main's calls.
    var c := OffChan(ch: core.Chan[OffBig].New(
        a,
        2,
    ).Must(), rounds: 1_000_000_000_000, sent: atomic.Atomic[i64].New(0),
        got: atomic.Atomic[i64].New(0))
    var hs: [4]i64 = [0; 4]
    unsafe "c outlives every thread: each is joined below, before c goes" {
        arg := raw.PtrCast[OffChan, u8](raw.OfMut(mut c))
        for t in 0..2 {
            r := sys.ThreadStartJoin(OffChanThread, arg, 1 << 20)
            Assert(r.err == core.SysErr.None)
            hs[t] = r.value
        }
    }
    // Receiving tasks contend with the threads first, so a contended
    // ChanLock leaves the native Io in the channel and Main's later lock
    // waits take the slow path. The threads feed them, so every task ends
    // with the scope while the channel stays open.
    scope s := env.io.Scope() {
        for _ in 0..4 {
            s.go ExtChanRecvN(env.io, &c, 2_000)
        }
    }
    Assert(c.got.Load(atomic.SeqCst) == 8_000)
    // Main is in no scope now: no other task lives.
    Assert(core.TaskDepth() == 0)
    st := ExtChanStackNew()
    var ext := EnterExternalStack(st.lo, st.hi)
    for i in 0..50_000 {
        open := ExtChanCall(&st, &c, i == 49_999, true)
        // Only Main closes the channel, in its last call.
        Assert(open || i == 49_999)
        // Only Main receives: ChanReady true means a value is buffered or
        // the channel is closed, so this Recv does not wait.
        if core.ChanReady(&c.ch) {
            v := c.ch.Recv(env.io) else {
                OffBigOf(0)
            }
            if v.w[0] == 1 {
                _ = c.got.FetchAdd(1, atomic.SeqCst)
            }
        }
    }
    ext.Leave()
    ExtChanStackFree(st)
    for t in 0..2 {
        _ = Blocking(env.io, hs[t], OffChanJoin) else {
            Assert(false)
            0
        }
    }
    for {
        _ = c.ch.Recv(env.io) else break
        _ = c.got.FetchAdd(1, atomic.SeqCst)
    }
    Assert(c.sent.Load(atomic.SeqCst) == c.got.Load(atomic.SeqCst))
    Assert(c.got.Load(atomic.SeqCst) > 0)
    OffChan(ch, ..) := c
    ch.Free(a)
}
