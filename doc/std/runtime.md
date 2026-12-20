# std.runtime

`std.runtime` describes the running program and gives a few controls over the runtime. It tells you how many processors and carrier threads there are and how much stack is left, registers custom external JIT or fiber stacks, and provides an exact LIFO shadow-stack for moving garbage collectors. It runs a blocking C call without holding a carrier, gives wakes that any thread may send, and starts OS threads of their own. It also writes crash dumps and holds the fault filters and the panic hook. Most programs never import it. Reach for it when you embed an interpreter, a JIT, or a moving GC, call C libraries that block or need one thread, or handle crashes.

Read the [library guide](README.md) first. Tasks and scopes are in [the reference](../reference.md#12-concurrency).

```mk
// verdict: parse
import std.runtime
```

## Contents

- [The main pieces](#the-main-pieces)
- [Carriers, tasks and stacks](#carriers-tasks-and-stacks)
- [Custom external stacks](#custom-external-stacks)
- [Exact GC roots](#exact-gc-roots)
- [Blocking foreign calls](#blocking-foreign-calls)
- [Poller readiness](#poller-readiness)
- [Wakers](#wakers)
- [Threads of their own](#threads-of-their-own)
- [Calls from C](#calls-from-c)
- [Fault filters](#fault-filters)
- [Panics](#panics)
- [A foreign Io](#a-foreign-io)
- [Examples](#examples): [runtime facts](#runtime-facts), [run a blocking call](#run-a-blocking-call), [cooperative yields and stoppable blocking calls](#cooperative-yields-and-stoppable-blocking-calls), [exact shadow-stack roots](#exact-shadow-stack-roots), [custom external stack registration](#custom-external-stack-registration), [a thread of its own](#a-thread-of-its-own), [resume from a fault](#resume-from-a-fault), [write a crash dump](#write-a-crash-dump)
- [API](#api)

## The main pieces

| Task | Use |
|---|---|
| Count processors and carrier threads | `Processors`, `Carriers` |
| Check the stack before recursing deeper | `StackBounds`, `StackRemaining` |
| Register a custom JIT, Wasm, or fiber stack | `EnterExternalStack`, `WithExternalStack`, `ExternalStack.Leave` |
| Maintain an exact shadow-stack of moving-GC roots | `RootScope`, `Root`: `New`, `NewWithSlab`, `Push`, `Visit` (unsafe), `Get`, `Set`, `Pop`, `Free` |
| Yield cooperatively when sibling work or timers wait | `YieldIfNeeded` |
| Read the CPU's cycle counter | `Cycles` |
| Hint branch prediction and cold paths | `Likely`, `Unlikely`, `Cold` |
| Run a C call that blocks its thread | `Blocking`, or `BlockingStop` with `Stop.Stopped` |
| Wait on a raw fd's poller readiness (Linux/macOS) | `Ready`, `ReadyRead`, `ReadyWrite` |
| Wake a task from any thread | `Waker`: `New`, `Wait`, `Wake` |
| Run code on one OS thread | `Dedicated`, `Thread`, `TryThread` and `Joined.Join` |
| Get the current task's `Io` from C-called code | `TaskIo` |
| See hardware faults first | `AddFaultFilter`, `RemoveFaultFilter`, `FaultContext`, `FaultAction`, `FaultKind`, `FilterId` (unsafe) |
| Write a crash dump | `WriteDump` |
| Run code at a panic | `export extern MkPanicHook(info: &runtime.PanicInfo)` |
| Make an `Io` over your own operations | `ForeignIo`, `IoTable`, `InertTable` (unsafe) |

Everything here is safe except `AddFaultFilter`, `RemoveFaultFilter`, `ForeignIo`, `ForeignContext` and `RootScope.Visit`, which are callable only in `unsafe` (E1101).

## Carriers, tasks and stacks

Mk code runs as tasks on a pool of carrier threads. `Carriers` is the number of carriers: the `MK_CARRIERS` environment variable when set, a library's start option, or else `Processors`, the processor count the OS reports for this process.

`MK_CARRIERS` is from 1 to 256, and a larger value counts as 256. Unset or below 1, there is one carrier per logical processor. A carrier runs one task until that task waits or yields, and never preempts it mid-instruction. Non-parking operations that run on `Io` — non-blocking channel sends and receives (`Chan.Send`, `Chan.Recv`), immediately ready socket or poller I/O, and `YieldIfNeeded(io)` — draw from a per-carrier cooperative budget (32 operations) and check whether a cooperative yield was flagged, a runnable sibling task sits on a local or global queue, a timer is due, or poller completions wait with no idle carrier (including under `MK_CARRIERS=1` and `Dedicated`), switching out cleanly when sibling work is ready. Tight compute loops can call `YieldIfNeeded(io)` directly without adding idle switches when nothing is waiting.

A lightweight stuck-carrier monitor starts lazily when user tasks make synchronous C `extern` calls on a carrier's system stack. While carriers or timers are active, it checks whether a carrier stays stalled inside one task slice past a short threshold while runnable work, due timers, or pending I/O wait: it flags cooperative yield on long non-extern slices and wakes an idle carrier, starts an unstarted carrier, or spawns a temporary stand-in carrier if every started shared carrier is blocked inside C `extern` code.

Tasks move between carriers, so there is no thread-local storage: the runtime finds the current task from the stack pointer, falling back to the calling OS thread's active carrier when running off a task slot on a custom stack. Pass a program's context to the code that needs it, as `sys` is passed.

`StackBounds` is the running task's usable stack, with its guard page left out, or a carrier's system stack when called on one. `StackRemaining` is the distance from the stack pointer to the low bound. It costs a handful of instructions, so an interpreter can check it on every call and fail with its own error well before the guard page. `Cycles` reads the CPU's cycle counter, which never decreases on one thread; it cannot run at compile time.

## Custom external stacks

When a task switches its stack pointer onto a JIT, Wasm, or fiber stack `[lo, hi)`, `EnterExternalStack(lo, hi)` (returning a linear `ExternalStack` guard whose `Leave()` restores the prior registration) or `WithExternalStack(lo, hi, body)` registers that stack range for the running task in LIFO order.

- While executing inside `[lo, hi)`, `StackBounds`, `StackRemaining`, `TaskIo`, `export extern` callbacks, heap magazines, and `AddFaultFilter` fault routing resolve the active task and carrier directly without spawning a rogue task.
- Pass `lo: 0, hi: 0` when the custom stack's bounds are unknown: task/carrier resolution stays active while `StackBounds` returns `(0, 0)`. Non-zero bounds with `lo >= hi` or only one zero bound panic with code 8.
- Even without calling `EnterExternalStack`, off-slot execution on a carrier thread falls back to the OS thread's active carrier (`TaskIo` and `export extern` callbacks resolve the active task, while `StackBounds` returns `(0, 0)`).

## Exact GC roots

`RootScope` and `Root[T]` provide a conservative-free, exact LIFO shadow-stack for moving garbage collectors and runtimes that relocate heap objects across safepoints.

- `RootScope.New()` (default 64 slots per slab) and `RootScope.NewWithSlab(slab_slots)` (clamped to 4096) allocate a scope backed by chunked contiguous slabs; shrinking reclaims excess empty slabs while retaining at most one spare slab.
- `rs.Push(v)` pushes any 1–8 byte `Plain` value or raw pointer (`SizeOf[T]() > 0 && SizeOf[T]() <= 8 && AlignOf[T]() <= 8`) onto the shadow-stack and returns a linear `Root[T]` borrowing `&RootScope`. (Under Mk's compile-time `requires SizeOf[T]()` stage rule, `T` is a built-in scalar/pointer type—including `*S` to any struct—or an imported `Plain` struct.)
- `Push(v)` and `Set(v)` take `v into self`: a rooted value's loans must outlive the scope. A scope from `New` holds only static loans, so rooting a reference to a frame value is `E0605`; a handle (`u64`, an integer, a raw pointer, a plain struct of them) has no loans and roots freely. A value `Get` reads back (a static reference, a fn value) stays valid after `Pop`.
- Pair `Push` with `defer r.Pop()` and `RootScope` with `defer rs.Free()`: leaking a `Root` or `RootScope` is caught at compile time with `E0402`, freeing a `RootScope` while any `Root` still borrows it is `E0503`, and popping out of LIFO order panics with code 8.
- `Root.Get`, `Root.Set`, and `RootScope.Visit(fn(slot: mut u64))` access slab slots through opaque volatile memory-barrier runtime helpers so the optimizer cannot reuse stale pre-relocation addresses cached in registers across safepoint calls. Re-entrant `Visit`, or `Push`/`Pop`/`Free` during `Visit`, panics with code 8.
- `Visit` is called only inside `unsafe` (`E1101`): its visitor writes raw slot words, and `Get` reads each back as its root's `T`, so the caller answers for every word written being a valid `T` (a relocated handle, never a forged reference).

## Blocking foreign calls

A carrier that sits in a blocking C call cannot run other tasks. `Blocking(io, state, f)` runs `f(state)` on the runtime's blocking pool instead, off the carriers, and returns its result. For a cooperative C or foreign loop that can check for cancellation, `BlockingStop(io, f)` passes `&Stop` instead of taking `state` by value.

- A cancel that reaches the job while it waits in the pool's queue takes it out unrun. Both `Blocking` and `BlockingStop` then fail with `Canceled` (with `Blocking`, the caller still owns `state`, as a failed `Chan.Send` leaves the value with the sender).
- Once `f` has started in `Blocking`, it runs to its end uncancellably and its result is returned, cancelled or not.
- Once `f(&stop)` has started in `BlockingStop`, a cancel or deadline expiry sets `stop.Stopped()` to `true` and interrupts the pool thread, so cooperative foreign code can wind down and return its result cleanly.
- Off a task, or with an `Io` that is not the runtime's own (a `Sim`'s), `f` runs on the calling thread (`stop.Stopped()` stays `false` in `BlockingStop`).
- The pool is shared with std's own blocking work, such as file system calls: 64 threads, plus threads for long waits, at most 1,024 in all, each running on an 8 MiB stack.

## Poller readiness

`Ready(io, fd, events)` waits on the task poller (`io_uring` / `epoll` on Linux, `kqueue` on macOS) until the raw file descriptor `fd` is ready for any bit in `events` (`ReadyRead`, `ReadyWrite`, or `ReadyRead | ReadyWrite`), returning the ready bitmask, `Canceled` if `io`'s scope is cancelled, or `OsError` if the kernel refuses `fd`. External descriptors not permanently attached to the poller are registered temporarily for the wait and removed when it ends. On Windows and under non-native `Io` (`Sim`, `ForeignIo`), `Ready` fails with `Unsupported`.

## Wakers

A `Waker` is a wake that one task waits for and any thread may give, a foreign thread included. It is one word, so it can live in a `var` global or in memory a C library keeps a pointer to. A C callback calls `Wake`, and a task blocked in `Wait` resumes.

- A `Wake` before the `Wait` is kept, and the next `Wait` returns at once.
- `Wait` may return early, as a wait on an atomic word does, so check the condition you wait for and wait again.
- `Wait` fails with `Canceled` when its scope is cancelled. Off a task, `Wait` is panic 16.

## Threads of their own

Some C libraries must always be called from the thread that set them up.

- `Dedicated(io)` returns an `Io` whose tasks, and their tasks, run on one carrier thread of their own. That carrier never takes work from other carriers and is never robbed of its own, and it lives until the library stops or the process exits. A `NoCancel` copy of a dedicated `Io` is dedicated too.
- `Thread(io, f)` starts a new carrier and runs `f` on it with a full `Io` pinned to it, outside `io`'s scopes: cancelling the caller's scope does not reach `f`. The result, `Joined`, is linear: `Joined.Join(io)` waits for the carrier to end. `Join` can be cancelled, as any wait on an `Io` can, so it never blocks a carrier past a deadline; on `Canceled` the `Joined` is still yours, to join again.
- Use `TryThread(io, f)` when you can do the work synchronously or reject it. On native I/O it tries once for a free task slot. If the runtime cannot obtain the carrier record, slot or OS thread, it returns `ThreadUnavailable`. The worker has never run, so the caller still owns the pending work and has no handle to join. After success, join the returned `Joined` even if the worker has already finished.
- With a `Sim`'s or another non-native `Io`, `Dedicated` returns the `Io` as it is. Both `Thread` and `TryThread` run `f` on the calling task before returning a handle.
- `Dedicated` and `Thread` panic with code 8 when all 256 carrier records are in use or the OS refuses a thread. `Thread` waits for a free task slot on a task. A spawn through the pinned `Io` of an ended worker panics with code 8 for either start API. A failure inside a worker follows the usual panic rules.

A worker that can also run on the caller's thread can fall back synchronously. If the work requires a fresh OS thread, propagate `ThreadUnavailable` instead. An embedder can hold the successful handle between exports and join it before stopping the library.

```mk
// verdict: ok
import std.runtime

RunOrJoin(io: Io, work: fn(Io)) {
    worker := runtime.TryThread(io, work) else {
        work(io)
        return
    }
    for {
        worker.Join(io.NoCancel()) else { continue }
        return
    }
}
```

## Calls from C

C may call an `export extern` function off a task: from a foreign thread, or from a carrier thread outside a task. The function then runs as a new task of its runtime while the calling thread waits. So it may wait, sleep and do I/O, in an executable as in a library; `TaskIo` gives it the task's `Io`. Called on a carrier's system stack, inside a task's own `extern` call, it is a direct call, and a suspension in it is panic 16. Before the runtime starts there is no task to run it on: a `"static-crt"` archive's constructors and TLS callbacks must not call it ([linking libraries](../reference.md#linking-libraries)).

A [hosted library](../packages.md#15-libraries) starts on the first ordinary export or an earlier `<name>_mk_start(options)`. Each call from a foreign host thread gets a task on the shared carriers. The host thread waits for its own result. Calls from different threads can overlap. The runtime does not serialize exports or bind them to the first carrier.

An export can pass the process heap to scoped work without an `unsafe` block. Both tasks can also call `LibraryHeap()` themselves. The following export releases the buffer before its scope ends.

```mk
// verdict: ok
import std.runtime

Fill(heap: &Heap, status: mut i32) {
    alloc := heap.Alloc()
    var xs := HeapList[int].New(alloc)
    defer xs.Free(alloc)
    xs.Push(alloc, 42) else { return }
    *status = 0
}

export extern WarmUp(): i32 {
    io := runtime.TaskIo() else { return 1 }
    heap := runtime.LibraryHeap() else { return 1 }
    var status: i32 = 2
    scope work := io.Scope() {
        work.go Fill(heap, mut status)
    }
    return status
}
```

A spinning task or a synchronous foreign call occupies one carrier. With another shared carrier available, independent exports, spawned tasks and channel wakeups can still run. There is no preemption guarantee when all carriers are occupied. Tasks on the same `Dedicated` thread still take turns. Call `YieldIfNeeded(io)` in long loops and use [`Blocking`](#blocking-foreign-calls) for a foreign wait, particularly with one carrier. The pool function itself runs off-task. A callback with live C frames on a carrier's system stack must return before that carrier can suspend.

Finish all scopes and join every `Thread`, including one held between calls. `<name>_mk_stop()` returns 1 while a call or join handle is outstanding. The host can finish that work and retry. A successful stop joins the shared and dedicated carriers and ends the pool. Calls arriving during stop wait for its outcome. After a successful stop an ordinary export still raises panic 16 before its body runs. The heap and stack regions stay reserved until process exit.

## Fault filters

`AddFaultFilter(f)` registers a fault filter and returns a `FilterId`; `RemoveFaultFilter(id)` removes it dynamically. Fault filters let a JIT, a garbage collector or a sandbox see a hardware fault before Mk reports it, and sometimes resume.

- Filters run in the order added, before Mk's own report. Each gets a `FaultContext`: the `FaultKind`, the address, `Pc`, `Sp` and the general registers. It returns `FaultAction.Pass`, or `FaultAction.Resume` with a context it edited, which the handler installs.
- A filter runs inside the fault. It must not take a lock, allocate or suspend. On Windows a filter runs on the faulting stack: during a task's stack overflow it has 8 KiB, out of the 16 KiB the runtime keeps for the report. On Linux and macOS filters run on the carrier's 64 KiB alternate signal stack. A fault inside a filter ends the process with `panic: fault in a fault filter`, status 101.
- The fault filter table grows dynamically with no fixed 16-filter ceiling, and `RemoveFaultFilter(id)` unregisters a filter (preserving the order of remaining filters and reclaiming retired snapshot pages once active handlers leave). `Reg(n)` numbers the registers as the target encodes them, `RegCount()` of them: x86_64's 16 (0 rax, 1 rcx, ..., 15 r15) or aarch64's x0 to x30 and sp (31).

Which faults reach the filters depends on the target:

| Target | Faults the filters see |
|---|---|
| Windows | A stack overflow (in a library, one in its own code or on a stack Mk made); an access or illegal-instruction fault in Mk code; any fault whose `pc` is in a code region; any other access or illegal-instruction fault on a thread std started (a carrier, a blocking-pool thread) or on a task's or a carrier's stack (in a program with no task, every one), whatever its `pc`, C code's or a system DLL's. The filters see it before the C code's own `__try`, and one they all pass goes on to that handler or the system, as without filters. |
| Linux, macOS | A `SIGSEGV`, `SIGBUS` or `SIGILL` that Mk owns: its `pc` in the executable's image, on the main thread or a thread std started, or on a task's or a carrier's stack; any fault in a code region. A fault in C code outside the image on a foreign thread, and a signal another process or thread sends, get the signal's default action, raised again at once. |

- `FaultKind.Stack` is an access to a guard page the runtime knows, a task's or a carrier's, and is reported as a stack overflow wherever its `pc` is.
- A fault in a [`std.vm`](vm.md) code region goes to the filters, and is never reported as a fault in Mk code. One that no filter resumes ends the process with `panic: fault in a code region`, status 101.
- C code that installs its own signal handler replaces std's.

## Panics

A [panic](../reference.md#panics) prints a report and ends the process with status 101. `WriteDump(path)` writes a crash dump of the running process: a minidump on Windows, which a debugger opens. On every other target it fails with `Unsupported`.

A package may define a panic hook. It is called once per panic, before the report, and never for a nested panic. When it returns, the report is written and the process ends. When the hook itself panics, the first panic's report is written instead, and when writing a report panics, because its message or position cannot be read, the report is the fixed line `panic: (the report could not be written)`. Either way the process ends with status 101.

```mk
// verdict: ok
import std.runtime

// MkPanicHook writes a crash dump before Mk's report.
export extern MkPanicHook(info: &runtime.PanicInfo) {
    runtime.WriteDump("crash.dmp") else {}
}

export Main(sys: &System) {
    xs := [1, 2, 3]
    i := sys.args.Len() + 5
    _ = xs[i] // panics with code 2
}
```

```text
$ mk run hook.mk
panic: bounds at hook.mk:12:9
backtrace:
  Main (hook.mk)
```

On Windows the hook wrote crash.dmp before the report. `PanicInfo` holds only C ABI values (`code`, `message`, `file`, `line`, `column`), so a hook may be written in C. `PanicInfo.code` names the cause; the numbering only grows.

| Code | Cause |
|---|---|
| 1 | Integer overflow |
| 2 | Index or slice bounds |
| 3 | Division by zero |
| 4 | Shift amount |
| 5 | `Cast` |
| 6 | `Must` |
| 7 | `Assert` |
| 8 | `Panic`, and a library's own checks |
| 9 | Stack limit |
| 10 | A `str` slice off a scalar boundary |
| 11 | `FreeEmpty` of a non-empty container |
| 12 | The wrong allocator |
| 13 | An enum tag |
| 14 | A contract |
| 15 | Unreachable code |
| 16 | A suspending `Io` operation where none may suspend: in a function called from C after its library's stop, inside a task's own `extern` call, or `Atomic.Wait` off a task |

## A foreign Io

An `Io` is a table of operations. `ForeignIo(ctx, table)` makes a linear `Foreign` whose `Io` runs a program's own table, as `mem.Custom` makes an `Alloc` over a program's own functions ([mem](mem.md)). Use it to host Mk code inside another event loop.

- Each entry receives that `Io`, and finds `ctx` through `ForeignContext(io)`.
- `IoResult`, `SysErr`, `IoStat`, `IoAddr`, `IoChild`, `IoCallArgs` and `IoWords` are the records the entries take and return. `InertTable` is a table whose every entry answers `Other` and does nothing: copy it with `var t := runtime.InertTable` and set the entries your host provides.
- A wake with no `Io` (`Atomic.Wake`, `Waker.Wake`) calls each live `Foreign`'s wake entry from the waking thread, so a wake entry must not suspend.
- `Foreign.Release` waits for the entries in flight, on a task by yielding it to the scheduler, so a parked entry delays it. Afterwards every copy of the `Io` answers `Canceled`. An entry must not release its own `Foreign`: it would wait for itself for ever.
- Up to 256 `Foreign`s live in static storage with no allocation; beyond 256, additional 256-slot chunks are committed on demand up to 65,536 live `Foreign`s (exceeding 65,536 or failing to commit backing pages panics with code 8).

## Examples

Each program runs as written with `mk run`, except the fault filter, which needs `unsafe`: put it in a package whose manifest lists its module in `unsafe_modules` ([packages](../packages.md#2-the-manifest)).

### Runtime facts

```mk
// verdict: ok
import std.runtime

// Depth recurses until less than 64 KiB of stack is left, and returns how
// deep it got: an interpreter's guard against running off its stack.
Depth(n: int): int {
    if runtime.StackRemaining() < 64 << 10 {
        return n // a real interpreter fails with its own error here
    }
    return Depth(n + 1)
}

export Main(sys: &System): WriteError!void {
    procs := runtime.Processors()
    carriers := runtime.Carriers()
    try sys.Print("processors >= 1: {p}, carriers >= 1: {c}\n", (p: procs >= 1, c: carriers >= 1))
    (lo, hi) := runtime.StackBounds()
    try sys.Print("stack known: {known}\n", (known: hi > lo))
    try sys.Print("deep enough: {deep}\n", (deep: Depth(0) > 100))
    t0 := runtime.Cycles()
    t1 := runtime.Cycles()
    try sys.Print("cycles never go back: {ok}\n", (ok: t1 >= t0))
}
```

```text
$ mk run facts.mk
processors >= 1: true, carriers >= 1: true
stack known: true
deep enough: true
cycles never go back: true
```

- The counts and bounds vary by machine, so the program prints comparisons. Print `procs` or `hi - lo` to see your own.

### Run a blocking call

```mk
// verdict: ok
import std.runtime

// Lookup stands in for a C library call that blocks its thread, such as a
// synchronous DNS lookup. Blocking runs it on the blocking pool.
Lookup(id: int): int {
    var x := id
    for _ in 0..1000 {
        x = (x * 31 + 7) % 1000003
    }
    return x
}

// Ask runs a lookup in a task, and notes whether it was cancelled.
Ask(io: Io, canceled: mut bool) {
    _ = runtime.Blocking(io, 2, Lookup) else {
        *canceled = true // the scope was cancelled first, so Lookup never ran
        return
    }
}

export Main(sys: &System): Canceled|WriteError!void {
    v := try runtime.Blocking(sys.io, 1, Lookup)
    try sys.Print("lookup 1: {v}\n", (v))

    var canceled := false
    scope s := sys.io.Scope() {
        s.Cancel()
        s.go Ask(sys.io, mut canceled)
    }
    try sys.Print("lookup 2 cancelled: {canceled}\n", (canceled))
}
```

```text
$ mk run blocking.mk
lookup 1: 309041
lookup 2 cancelled: true
```

- `f` is a plain function of the state: pass everything it needs in `state`, and get everything back in its result.

### Cooperative yields and stoppable blocking calls

```mk
// verdict: ok
import std.atomic
import std.runtime
import std.time

// LoopStop runs on the blocking pool until stop.Stopped() turns true.
LoopStop(stop: &runtime.Stop): int {
    var ticks := 0
    for !stop.Stopped() {
        ticks += 1
    }
    return ticks
}

// ComputeYield yields only when sibling work or a timer is due.
ComputeYield(io: Io, done: &atomic.Atomic[u32]) {
    for done.Load(atomic.SeqCst) == 0 {
        runtime.YieldIfNeeded(io) else {
            return
        }
    }
}

SignalDone(io: Io, done: &atomic.Atomic[u32]) {
    io.Sleep(time.Millis(10)) else {}
    done.Store(1, atomic.SeqCst)
}

export Main(sys: &System): Canceled|WriteError!void {
    done := atomic.Atomic[u32].New(0)
    d := runtime.Dedicated(sys.io)
    scope sc := d.Scope() {
        sc.go ComputeYield(d, &done)
        sc.go SignalDone(d, &done)
    }
    var ticks := 0
    scope sd := sys.io.Scope() {
        sd.CancelAfter(time.Millis(15))
        ticks = runtime.BlockingStop(sys.io, LoopStop) else {
            0
        }
    }
    _ = runtime.Ready(sys.io, 0, runtime.ReadyRead) else {}
    try sys.Print("yielded and stopped: {ok}\n", (ok: done.Load(atomic.SeqCst) == 1 && ticks >= 0))
}
```

```text
$ mk run coop.mk
yielded and stopped: true
```

### Exact shadow-stack roots

```mk
// verdict: ok
import std.runtime

export Main(sys: &System): WriteError!void {
    var rs := runtime.RootScope.NewWithSlab(4)
    defer rs.Free()

    var h1 := rs.Push(u64(0x1000))
    defer h1.Pop()
    var h2 := rs.Push(u64(0x2000))
    defer h2.Pop()

    // Relocate every live root slot in place across safepoints.
    unsafe "every slot of rs holds a u64 handle" {
        rs.Visit(fn(slot: mut u64) {
            *slot = *slot + 0x400
        })
    }

    h1.Set(h1.Get() + 8)
    try sys.Print("roots={len} h1={a:x} h2={b:x}\n", (len: rs.Len(), a: h1.Get(), b: h2.Get()))
}
```

```text
$ mk run roots.mk
roots=2 h1=1408 h2=2400
```

Forgetting to `Pop` a `Root[T]` does not compile:

```mk
// verdict: reject E0402
import std.runtime

LeakRoot(rs: &runtime.RootScope): u64 {
    r := rs.Push(u64(7)) // <- E0402
    return r.Get()
}
```

Rewriting slots outside `unsafe` does not compile, since `Get` would read a forged word back as its root's type:

```mk
// verdict: reject E1101
import std.runtime

Forge(rs: &runtime.RootScope) {
    rs.Visit(fn(slot: mut u64) { // <- E1101
        *slot = 16
    })
}
```

Nor does rooting a reference to a frame value, which would dangle once the frame ends:

```mk
// verdict: reject E0605
import std.runtime

export Main(sys: &System) {
    _ = sys
    var rs := runtime.RootScope.New()
    defer rs.Free()
    x := 41
    r := rs.Push[&int](&x) // <- E0605
    r.Pop()
}
```

### Custom external stack registration

```mk
// verdict: ok
import std.runtime

export Main(sys: &System): WriteError!void {
    // Nested LIFO registrations: outer unknown bounds, inner explicit range.
    var outer := runtime.EnterExternalStack(0, 0)
    defer outer.Leave()

    var ran := false
    runtime.WithExternalStack(0x10000, 0x20000, fn() {
        (lo, hi) := runtime.StackBounds()
        ran = hi > lo
    })
    try sys.Print("external stack ran: {ran}\n", (ran))
}
```

```text
$ mk run extstack.mk
external stack ran: true
```

### A thread of its own

```mk
// verdict: ok
import std.atomic
import std.runtime

// Squares holds what Worker computed; a global, since f takes only an Io.
var Squares: atomic.Atomic[i64] = atomic.Atomic[i64].New(0)

// Worker runs on a carrier thread of its own, as code bound to one OS
// thread needs. Tasks it spawns run on that thread too.
Worker(io: Io) {
    scope s := io.Scope() {
        for i in 1..5 {
            s.go Square(i)
        }
    }
}

Square(i: int) {
    _ = Squares.FetchAdd(i64(i * i), atomic.SeqCst)
}

// JoinAll joins j; a Join cut short by a cancel is retried on a NoCancel Io,
// since j is still the caller's after Canceled.
JoinAll(j: runtime.Joined, io: Io) {
    j.Join(io) else {
        JoinAll(j, io.NoCancel())
    }
}

export Main(sys: &System): Canceled|WriteError!void {
    JoinAll(runtime.Thread(sys.io, Worker), sys.io)
    try sys.Print("sum of squares 1..4: {n}\n", (n: Squares.Load(atomic.SeqCst)))

    w := runtime.Waker.New()
    w.Wake()           // a Wake before the Wait is kept
    try w.Wait(sys.io) // so this returns at once, and consumes it
    try sys.Print("kept wake consumed\n")
}
```

```text
$ mk run thread.mk
sum of squares 1..4: 30
kept wake consumed
```

- `Joined` is linear, so the compiler makes you join every `Thread`, also on the path where `Join` was cancelled.

### Resume from a fault

```mk
// verdict: ok
import std.raw
import std.runtime
import std.vm

// mov eax, [0]; ret: generated code that reads address 0, as a JIT's
// implicit null check does. The load is 7 bytes long.
const NullLoad: [8]u8 = [0x8B, 0x04, 0x25, 0x00, 0x00, 0x00, 0x00, 0xC3]

// NullCheck turns a read of address 0 into a result of 0xFFFF: it sets
// eax and resumes after the load. Every other fault goes on to the next
// filter and then to Mk's report. It takes no lock, allocates nothing
// and never suspends, as a filter must.
NullCheck(ctx: &runtime.FaultContext): runtime.FaultAction {
    if ctx.Kind() != runtime.FaultKind.Access || ctx.Addr() != 0 {
        return runtime.FaultAction.Pass
    }
    var c := *ctx
    c.SetReg(0, 0xFFFF) // rax, register 0
    c.SetPc(c.Pc() + 7) // skip the load
    return runtime.FaultAction.Resume(ctx: c)
}

export Main(sys: &System): vm.Error|WriteError!void {
    unsafe "NullLoad is a whole function, flushed before the call; NullCheck resumes only its load" {
        id := runtime.AddFaultFilter(NullCheck)
        defer runtime.RemoveFaultFilter(id)
        var code := try vm.CodeRegion.New(4096)
        onerr code.Release()
        var w := try code.Edit()
        (mut w.Bytes()[0..8]).CopyFrom(NullLoad[..])
        w.Flush(0, 8)
        w.Done()
        f := raw.FnFromAddr[fn(): u32](code.Entry(0))
        try sys.Print("f() = {v:x}\n", (v: f()))
        code.Release()
    }
}
```

```text
$ mk run .
f() = ffff
```

- The fault is in a code region, so it reaches the filters on Windows, Linux and macOS alike. Registers are numbered as x86_64 encodes them: 0 is `rax`, 4 is `rsp`.
- See [std.vm](vm.md) for code regions.

### Write a crash dump

```mk
// verdict: ok
import std.fs
import std.runtime

export Main(sys: &System): fs.Error|WriteError!void {
    match runtime.WriteDump("app.dmp") {
        ok(_) {
            info := try fs.Stat(sys.io, "app.dmp")
            try sys.Print("wrote app.dmp: {big}\n", (big: info.size > 0))
            try fs.Remove(sys.io, "app.dmp")
        }
        err(e) {
            match e {
                runtime.Unsupported { try sys.Print("no dumps on this target\n") }
                runtime.OsError(code) { try sys.Print("the OS refused: {code}\n", (code)) }
                _ { try sys.Print("could not write app.dmp\n") }
            }
        }
    }
}
```

```text
$ mk run dump.mk
wrote app.dmp: true
```

- That is the output on Windows. On Linux the program prints `no dumps on this target`.
- The dump holds every thread's stack and registers and the list of loaded modules. `WriteDump` runs on the calling stack and suspends the other threads while it reads them.

## API

<!-- api:begin -->
Stability: Stable.

### `AddFaultFilter`

```
export AddFaultFilter(f: fn(&FaultContext): FaultAction): FilterId
```

Adds f after the filters already added. Filters run on every later
fault that reaches them, in the order added, before Mk's own report,
until one returns Resume. A filter runs inside a fault: it must not
take a lock, allocate or suspend. A fault inside a filter ends the
process with `panic: fault in a fault filter`, status 101.

Which faults reach the filters differs by target. On Windows: a stack
overflow, an access or illegal-instruction fault in Mk code, any fault
whose pc is in a std.vm code region, and any other access or
illegal-instruction fault whose thread is one std started (a carrier, a
blocking-pool thread) or whose stack is a task's or a carrier's (in a
program with no task, every one), whatever its pc: C code's, a system
DLL's. The filters see such a fault before the C code's own handler
(`__try`), and one they all pass goes on to it, or to the system, as
it would without filters. On Linux: a
SIGSEGV, SIGBUS or SIGILL that Mk owns, which is one whose pc is in
the executable's image, whose thread is the main thread or one std
started, or whose stack is a task's or a carrier's; and any fault whose
pc is in a std.vm code region. One every filter passes is Mk's report.

macOS routes as Linux does.

On Linux, a fault in C code outside the image on a thread std did not
make gets the signal's default action, raised again at once, as on
Windows it gets the system's (in a program with no task, after the
filters). So does a SIGSEGV, SIGBUS or SIGILL that
another process or thread sends (kill, tgkill): it is not a fault and
is never reported as Mk's. C code that installs a signal handler of its
own replaces std's.

Grows dynamically when filters are added (panics with code 8 if OS page
backing cannot be committed). Callable only in unsafe (E1101).

### `Blocking`

```
export Blocking[T: Send](io: Io, state: T, f: fn(T): T): Canceled!T
```

- Flows: The result borrows from state and f.
- Errors: Canceled

Runs f(state) on the blocking pool, off the carriers, and returns its
result. Use it for a foreign call that blocks a thread, such as a C
library's wait or a raw system call, so that no carrier is held.

Fails with Canceled when io's scope is cancelled, or becomes cancelled
while the job waits in the pool's queue: the job is taken out unrun and
the caller still owns state, as a failed Chan.Send leaves the value
with the sender. On success state is consumed. Once f has started it
runs to its end and its result is returned, cancelled or not: a foreign
blocking call cannot be stopped from outside, so this is the one wait
a deadline cannot cut.

Off a task, or on an Io that is not the runtime's own (a Sim's), f runs
on the calling thread. The pool is shared with std's own blocking work:
64 threads plus the wait jobs, 1,024 threads in all, each on an 8 MiB
stack. O(1) besides f: one queue append and one park; allocates nothing on
the heap.

### `BlockingStop`

```
export BlockingStop[T: Send](io: Io, f: fn(&Stop): T): Canceled!T from io
```

- Errors: Canceled

Runs f(&stop) on the blocking pool, off the carriers, and returns its
result. Unlike Blocking, while f runs on the pool, stop.Stopped() turns true
and the pool thread is interrupted if io's scope is cancelled or expires,
letting cooperative foreign code finish early and return.

Fails with Canceled when io's scope is cancelled before f runs (at entry or
while queued). Once f starts, it runs to completion and returns its result.
Off a task or on a non-native Io, f runs on the calling thread with a Stop
whose Stopped() is false. The pool threads use 8 MiB stacks. O(1) besides f:
one queue append and one park; allocates nothing on the heap.

### `Carriers`

```
export Carriers(): int
```

The number of carrier threads in use: MK_CARRIERS, a library's start
option, or the processor count; 1 in a program with no task. O(1);
allocates nothing.

### `Cold`

```
export Cold()
```

Hints that the current execution path is cold. Marks the enclosing basic
block path cold for branch prediction and outgoing calls; no-op at compile
time. O(1); allocates nothing.

### `Cycles`

```
export Cycles(): u64
```

Reads the CPU's cycle counter: `rdtsc` on x86_64, `CNTVCT_EL0` on
aarch64. It never decreases on one thread. Its rate is the target's: on
x86_64 the time-stamp counter's, on aarch64 the generic timer's fixed
frequency (`CNTFRQ_EL0`), not the processor's clock. It cannot run at
compile time.

### `Dedicated`

```
export Dedicated(io: Io): Io
```

An Io whose tasks run on one carrier thread of their own, which never
steals work and is never stolen from. Use it for code that needs one OS
thread, such as a library bound to the thread that started it. Every
task spawned from a scope opened from this Io runs there, and so do
their tasks. It runs until the library stops or the process exits.
The carrier fires its tasks' sleeps; the shared carriers collect their
I/O completions. The Io's own operations run as io's do, on the
calling task.

A NoCancel copy of it is dedicated too, and io's own cancellation mask
is kept. A Sim's or another non-native Io is returned as it is, since a
Sim runs one task at a time already. A wrapping Io over a dedicated one,
such as std.sim's Recorder, is not dedicated: its scopes spawn on the
shared carriers. On Windows the carrier's thread handle stays open
until library stop or exit, so a handle check around the call counts it.

Panics (code 8) when all 256 carrier records are in use, or when the
OS refuses the thread. Past the free records above the carrier count,
each call lowers by one the count of shared carriers not yet started.
O(1) system calls; reserves an 8 MiB system stack and commits the
carrier's record.

### `EnterExternalStack`

```
export EnterExternalStack(lo: uint, hi: uint): ExternalStack
```

Registers a custom JIT, Wasm, or fiber stack [lo, hi) for the running
task so `export extern` callbacks invoked while the stack pointer runs
there resolve the active carrier and task directly instead of spawning
a rogue task. Pass lo: 0 and hi: 0 if the stack bounds are unknown;
StackBounds then returns (0, 0) while executing on that stack. Nestable
in LIFO order. Panics (code 8) when non-zero bounds satisfy lo >= hi or
only one bound is zero.
O(1) expected; allocates nothing.

### `Error`

```
export open type Error = Unsupported | OsError
```

Target and OS failures shared by WriteDump and Ready.

### `ExternalStack`

```
export linear struct ExternalStack
```

ExternalStack is the linear guard returned by EnterExternalStack;
Leave (typically via `defer ext.Leave()`) restores the task's
prior stack registration.

### `ExternalStack.Leave`

```
export ExternalStack.Leave(self)
```

Ends this external stack registration and restores any enclosing
registration in LIFO order.
O(1) expected; allocates nothing.

### `FaultAction`

```
export enum FaultAction
```

A filter's answer: Resume at the context it edited, which the handler
installs, or Pass to the next filter and after the last on as with no
filter: to Mk's own report, or, for a fault in C code on Windows, to
the C code's own handler or the system (AddFaultFilter).

Variants:

- `Resume(ctx: FaultContext)`: Resume at ctx, the context the filter edited.
- `Pass`: Pass the fault to the next filter, and after the last on as with no
  filter.

### `FaultContext`

```
export struct FaultContext
```

A fault's context: its kind and address, and the faulting thread's
general registers and program counter. A filter may edit them with the
setters and return the context with Resume. Reg(n) and SetReg(n)
number the registers as the target encodes them (RegCount of them): on
x86_64 0 rax, 1 rcx, 2 rdx, 3 rbx, 4 rsp, 5 rbp, 6 rsi, 7 rdi, 8 to 15
r8 to r15; on aarch64 0 to 30 x0 to x30, 31 sp.

### `FaultContext.Addr`

```
export FaultContext.Addr(&self): uint
```

The faulting address; for Stack, the stack pointer. O(1); allocates
nothing.

### `FaultContext.Kind`

```
export FaultContext.Kind(&self): FaultKind
```

What faulted. O(1); allocates nothing.

### `FaultContext.Pc`

```
export FaultContext.Pc(&self): uint
```

The program counter of the faulting instruction. O(1); allocates
nothing.

### `FaultContext.Reg`

```
export FaultContext.Reg(&self, n: int): u64
```

General register n, 0 to RegCount() - 1, in the order FaultContext
lists. Another n panics with the bounds code (2). O(1); allocates
nothing.

### `FaultContext.SetPc`

```
export FaultContext.SetPc(mut self, pc: uint)
```

Sets the program counter the thread resumes at. O(1); allocates nothing.

### `FaultContext.SetReg`

```
export FaultContext.SetReg(mut self, n: int, v: u64)
```

Sets general register n, 0 to RegCount() - 1. Another n panics with the
bounds code (2). O(1); allocates nothing.

### `FaultContext.SetSp`

```
export FaultContext.SetSp(mut self, sp: uint)
```

Sets the stack pointer: Reg(4) on x86_64, Reg(31) on aarch64. O(1);
allocates nothing.

### `FaultContext.Sp`

```
export FaultContext.Sp(&self): uint
```

The stack pointer: Reg(4) on x86_64, Reg(31) on aarch64. O(1);
allocates nothing.

### `FaultExit`

```
export FaultExit(code: u32): never
```

Terminates the process immediately with exit status `code` without running
runtime shutdown or taking any lock. Safe to call from inside a fault filter.

### `FaultKind`

```
export enum FaultKind
```

What faulted. Stack is an access to a guard page below a task's or a
carrier's stack: a stack overflow, reported as one wherever its pc is.
Access is any other read, write or execution the page does not allow.
Illegal is an illegal or privileged instruction (Windows'
EXCEPTION_ILLEGAL_INSTRUCTION and EXCEPTION_PRIV_INSTRUCTION, Linux's
SIGILL).

Variants:

- `Stack`: An access to a guard page below a task's or a carrier's stack: a stack
  overflow.
- `Access`: Any other read, write or execution the page does not allow.
- `Illegal`: An illegal or privileged instruction.

### `FaultWriteStderr`

```
export FaultWriteStderr(data: []u8)
```

Writes `data` directly to standard error without allocating, suspending,
or taking any runtime lock. Safe to call from inside a fault filter.

### `FilterId`

```
export struct FilterId
```

The registration of one filter. Pass it to RemoveFaultFilter to
unregister the filter when it is no longer needed.

### `Foreign`

```
export linear struct Foreign
```

A registered foreign operation table. It is linear, so it is always
released with Release, after which every copy of its Io answers
Canceled.

### `Foreign.Io`

```
export Foreign.Io(&self): Io
```

The Io of this Foreign. Copies may outlive it, and answer Canceled
after Release. O(1); allocates nothing.

### `Foreign.Release`

```
export Foreign.Release(self)
```

Ends the Foreign: waits for the entries in flight to return, and frees
its slot. No entry of the table runs after this, and every copy of the
Io answers Canceled. An entry that is parked, such as a sleep or a wait
the table hands to the native Io, delays Release until it returns.

On a task, Release waits by yielding the task through the scheduler,
with backoff, so an entry parked on the same carrier keeps running; off
a task, on a foreign thread, it yields the thread. An entry must not
release its own Foreign: it would wait for itself for ever, and this is
not detected. O(1) besides the wait; allocates nothing.

### `ForeignContext`

```
export ForeignContext(io: Io): *u8
```

The ctx that ForeignIo was given for io's Foreign, inside one of its
entries or anywhere its Io is live; null for an Io that is no live
Foreign's. Inside an entry it is the ctx even while another thread's
Release of the Foreign waits for that entry. Outside an entry, a
concurrent Release may make the answer stale as soon as it is returned.
Callable only in unsafe (E1101). O(1); allocates nothing.

### `ForeignIo`

```
export ForeignIo(ctx: *u8, table: &IoTable): Foreign
```

Makes an Io that runs a program's own operation table, as mem.Custom
makes an Alloc over a program's own functions. Each entry receives that
Io and finds ctx through ForeignContext. table and what ctx points at
must live until Release.

A wake with no Io (Atomic.Wake, Waker.Wake) calls every live Foreign's
wake entry with that Foreign's Io, from whatever thread called Wake, a
foreign one included, so a wake entry must not suspend. A wake entry
that itself calls Atomic.Wake or Waker.Wake, to reach the native wake,
is not called again from inside that call.

Callable only in unsafe (E1101). Up to 256 live Foreigns use static
storage and allocate nothing; beyond 256, additional 256-slot chunks
are committed on demand up to 65,536 live Foreigns. Panics with code 8
when 65,536 Foreigns are live or OS backing memory cannot be committed.
O(high_water) at worst to find a slot.

### `InertTable`

```
export const InertTable: IoTable
```

A table whose every entry does nothing and answers Other (os 0), to
copy and fill in: `var t := runtime.InertTable`, then set the entries a
host provides.

### `IoAddr`

```
export struct IoAddr
```

A network address as the udp, sendto, recvfrom and resolve entries take it:
ip, port, v6 and the IPv6 zone.

Fields:

- `ip: [16]u8`: The address in network order; an IPv4 address in ip[0..4], the rest 0.
- `port: u16`: The port, in host order.
- `v6: bool`: Whether ip holds an IPv6 address.
- `zone: u32`: The IPv6 scope id, 0 for none.

### `IoCallArgs`

```
export struct IoCallArgs
```

One call of the call entry: the operation, its route, its handles, bytes and
words, and its result.

Fields:

- `op: u32`: The IoOp constant that names the operation.
- `route: u32`: How the call runs: an IoRoute constant.
- `h: uint`: The runtime handle the call is on, 0 for none.
- `os: uint`: The OS handle behind h, which the native entry fills.
- `p: *u8`: The first input bytes: a pointer, with pn bytes.
- `pn: int`: The length of p in bytes.
- `q: *u8`: The second input bytes: a pointer, with qn bytes.
- `qn: int`: The length of q in bytes.
- `out: *u8`: The output bytes: a pointer, with room for outn bytes.
- `outn: int`: The length of out in bytes.
- `w: IoWords`: The scalar words in and out.
- `res: IoResult`: The call's result.
- `job: fn(*IoCallArgs)`: The native body that runs the operation, reading and writing this
  record.
- `stop: *u32`: On the blocking pool, the job's cancel word: 0 while it runs, 1 once a
  cancel or a deadline asked it to end. Null elsewhere.

### `IoChild`

```
export struct IoChild
```

The in-out record of the spawn entry: the child's stdio and inherited handle
in, its pipe ends and pid out.

Fields:

- `stdio: [3]u32`: In: how each of stdin, stdout and stderr is set up, IoStdInherit,
  IoStdNull or IoStdPipe.
- `inherit: uint`: In: a runtime socket handle the child inherits, 0 for none.
- `pipes: [3]uint`: Out: the runtime handle of the parent's end of each piped stream
  (stdin's is the write end), 0 where the stream is not a pipe.
- `pid: i64`: Out: the child's OS process id.

### `IoResult`

```
export struct IoResult
```

What an entry returns: value, or err with the OS's own code in os.

Fields:

- `value: i64`: The entry's result when err is None, such as a byte count or a runtime
  handle.
- `err: SysErr`: None on success, else the failure kind.
- `os: i64`: The OS's own error code when err is Other. On success some entries put
  a second result here, such as listen's bound port.

### `IoStat`

```
export struct IoStat
```

The records some table entries fill or take: a stat (IoStat), a
network address (IoAddr), a child's stdio (IoChild), and a call entry's
arguments (IoCallArgs) and words (IoWords).

Fields:

- `kind: u32`: IoKindFile, IoKindDir, IoKindLink or IoKindOther.
- `size: i64`: The size in bytes.
- `modified: i64`: The time of the last modification, in nanoseconds since the Unix epoch.

### `IoTable`

```
export struct IoTable
```

The operation table behind an Io: one fn per operation, each taking
the Io first. ForeignIo makes an Io over a table of a program's own.
IoTable and ForeignIo are provisional: they may change in a minor
release.

Fields:

- `open: fn(Io, str, u32): IoResult`: open(path, mode) opens a file; mode is 0, 1, 2 or the options form
  (IoOpenOptions). value is the runtime handle.
- `read: fn(Io, uint, mut []u8, i64): IoResult`: read(h, buf, pos) reads at most buf.Len() bytes at offset pos, or at the
  handle's position when pos is -1. value is the count; 0 is the end.
- `write: fn(Io, uint, []u8, i64): IoResult`: write(h, data, pos) writes data at offset pos, or at the handle's
  position when pos is -1. value is the count written.
- `size: fn(Io, uint): IoResult`: size(h) answers the file's size in bytes.
- `sync: fn(Io, uint): IoResult`: sync(h) flushes the file's data to its device.
- `close: fn(Io, uint): IoResult`: close(h) releases the handle. It is not a cancellation point.
- `rename: fn(Io, str, str): IoResult`: rename(src, dst) renames a file or directory.
- `remove: fn(Io, str): IoResult`: remove(path) removes the entry at path.
- `listen: fn(Io, str): IoResult`: listen(addr) binds a listener to "host:port". value is the runtime
  handle and os the bound port, so port 0 answers which port the OS chose.
- `accept: fn(Io, uint): IoResult`: accept(h) waits for one connection on the listener h. value is the new
  connection's runtime handle.
- `dial: fn(Io, str): IoResult`: dial(addr) connects to "host:port". value is the connection's runtime
  handle.
- `recv: fn(Io, uint, mut []u8): IoResult`: recv(h, buf) reads at most buf.Len() bytes from a connection. value is
  the count; 0 is the end of the stream.
- `send: fn(Io, uint, []u8): IoResult`: send(h, data) writes some of data to a connection. value is the count,
  which may be short.
- `now: fn(Io): IoResult`: now() answers the monotonic clock in nanoseconds, from an arbitrary
  start.
- `sleep: fn(Io, i64): IoResult`: sleep(nanos) suspends the caller for nanos nanoseconds on this Io's
  clock.
- `random: fn(Io, mut []u8): IoResult`: random(buf) fills buf with random bytes from the OS.
- `yield: fn(Io): IoResult`: yield() lets other tasks run before the caller continues.
- `signal: fn(Io, u32): IoResult`: signal(s) waits until the signal s arrives.
- `wait: fn(Io, *u32, u32): IoResult`: wait(addr, expected) suspends the caller while the word at addr holds
  expected, until a wake on it. It may return early.
- `wake: fn(Io, *u32, bool)`: wake(addr, all) wakes one waiter on the word at addr, or every one when
  all is true. It must not suspend.
- `mkdir: fn(Io, str): IoResult`: mkdir(path) makes a directory.
- `stat: fn(Io, str, mut IoStat): IoResult`: stat(path, st) fills st with the facts of the file at path.
- `opendir: fn(Io, str): IoResult`: opendir(path) opens a directory for reading. value is the runtime
  handle.
- `readdir: fn(Io, uint, mut []u8, mut IoStat): IoResult`: readdir(h, name, st) reads the next entry of the directory h: its name
  into name and its facts into st.
- `udp: fn(Io, IoAddr): IoResult`: udp(addr) makes a UDP socket bound to addr. value is the runtime handle
  and os the bound port.
- `sendto: fn(Io, uint, []u8, IoAddr): IoResult`: sendto(h, data, to) sends data as one datagram to to.
- `recvfrom: fn(Io, uint, mut []u8, mut IoAddr): IoResult`: recvfrom(h, buf, from) receives one datagram into buf and its sender's
  address into from. value is the count.
- `resolve: fn(Io, str, mut []IoAddr): IoResult`: resolve(host, out) writes the addresses of host into out. value is the
  count; a name with no answer is NotFound.
- `spawn: fn(Io, []str, mut IoChild): IoResult`: spawn(args, child) starts a program with the arguments args, set up and
  answered through child. value is the child's runtime handle.
- `procwait: fn(Io, uint): IoResult`: procwait(h) waits for the child h to end. value is its exit code.
- `prockill: fn(Io, uint): IoResult`: prockill(h) ends the child h at once.
- `inherited: fn(Io): IoResult`: inherited() answers the listening socket this process inherited from its
  parent, once; a second call is NotFound.
- `enter: fn(Io, u64)`: enter(id) runs on a task's own stack before the task runs and after
  each suspension point; id is the task's id.
- `leave: fn(Io, u64)`: leave(id) runs before each suspension point of a task and once when its
  function returns; id is the task's id.
- `deadline: fn(Io, *u8, i64, u32): IoResult`: deadline(rec, nanos, op) arms or disarms the deadline of a scope record.
- `stdio: fn(Io, u32, []u8): IoResult`: stdio(i, data) writes data whole to process stream i, 0 stdout or 1
  stderr.
- `call: fn(Io, *IoCallArgs): IoResult`: call(args) runs one OS operation described by args.

### `IoWords`

```
export struct IoWords
```

The four scalar words of a call-entry call, in and out.

Fields:

- `a: i64`: The first word; its meaning is the IoOp's.
- `b: i64`: The second word; its meaning is the IoOp's.
- `c: i64`: The third word; its meaning is the IoOp's.
- `d: i64`: The fourth word; its meaning is the IoOp's.

### `Joined`

```
export linear struct Joined
```

A running Thread. It is linear, so it is always joined with Join.

### `Joined.Join`

```
export Joined.Join(self, io: Io): Canceled!void
```

- Errors: Canceled

Waits until the Thread's carrier has ended, then joins its thread and
frees its record. The OS join runs on the blocking pool, so no carrier
is blocked.

Fails with Canceled when io's scope is or becomes cancelled, or its
deadline passes, while it waits. The Joined then stays the caller's, as
a failed Chan.Send leaves the value with the sender, to Join again, for
instance from a NoCancel Io. Off a task it is panic 16. O(1) besides
the wait; allocates nothing.

### `LibraryHeap`

```
export LibraryHeap(): ?&Heap
```

Borrows the process heap on a running library task, including a task
spawned by an export. Returns none before start, after stop, off a task
and in an executable. Asking never starts the runtime.

The heap is static, as Main's sys.heap is. The borrow keeps no task or
runtime alive. Finish scoped work and join every Thread before stopping
the library. O(1) and allocation-free.

### `Likely`

```
export Likely(cond: bool): bool
```

Hints that `cond` is usually true and returns `cond` unchanged. Lowers
inline to `llvm.expect.i1`; no-op at compile time. O(1); allocates nothing.

### `MonotonicNanos`

```
export MonotonicNanos(): u64
```

Returns a monotonic timestamp in nanoseconds from an arbitrary epoch
without requiring an `Io` capability. Safe to call from tasks, foreign
threads, and signal/fault contexts. O(1); allocates nothing.

### `OsError`

```
export error OsError(code: i64)
```

The OS refused, with its code (GetLastError on Windows).

### `PanicInfo`

```
export struct PanicInfo
```

What a panic hook receives: the panic code (see the panic code table
in the std.runtime docs), the message, and the source position of the
panicking code. Only C ABI values cross, so a hook may be written in C.

Fields:

- `code: u32`: The panic code.
- `message: str`: The panic's message.
- `file: str`: The source file of the panicking code.
- `line: int`: The line of the panicking code.
- `column: int`: The column of the panicking code.

### `Processors`

```
export Processors(): int
```

The number of processors the OS reports this process may run on. O(1)
after the first call's system call; allocates nothing.

### `Ready`

```
export Ready(io: Io, fd: uint, events: u32): Canceled|Error!u32
```

- Errors: Canceled|Error (Canceled, OsError(code: i64), Unsupported)

Waits on the task poller (Linux io_uring/epoll, macOS kqueue) until the OS
file descriptor fd is ready for any event in events (ReadyRead, ReadyWrite,
or ReadyRead | ReadyWrite), consuming no data. Returns the ready event bits.

Fails with Canceled when io's scope is cancelled before or during the wait,
Unsupported on Windows/Nutshell, on a non-native Io, or for an unsupported
event mask or descriptor, and OsError on OS failure. Off a task stack,
waiting is panic 16. O(1) system calls besides the wait; allocates nothing.

### `ReadyRead`

```
export const ReadyRead: u32
```

Event bit for runtime.Ready: fd is readable (or at end of stream / error).

### `ReadyWrite`

```
export const ReadyWrite: u32
```

Event bit for runtime.Ready: fd is writable (or in error).

### `RegCount`

```
export RegCount(): int
```

RegCount is how many general registers a FaultContext holds: 16 on
x86_64, 32 on aarch64 (x0 to x30 and sp). O(1); allocates nothing.

### `RemoveFaultFilter`

```
export RemoveFaultFilter(id: FilterId)
```

Removes the filter registration id so future faults no longer call it,
preserving the registration order of all remaining filters. Safe to call
multiple times with the same id (subsequent calls are no-ops). Filters
already executing on a concurrent thread's fault finish safely before
their snapshot is reclaimed. Callable only in unsafe (E1101).

### `Root`

```
export linear mut view struct Root[T: Plain]
```

Root[T] is a linear mutable view onto one live shadow-stack slot inside a
RootScope. Every pushed root must be consumed via Pop (`defer r.Pop()`),
otherwise the compiler rejects the leak with E0402.

### `Root.Get`

```
export Root[T].Get(&self): T
    requires SizeOf[T]() > 0 && SizeOf[T]() <= 8 && AlignOf[T]() <= 8
```

- Flows: The result borrows what self refers to; self is free after the call.

Reads the current root value from its slab slot through an opaque volatile
std.rt helper so LLVM never reuses a cached pre-GC pointer across calls.
Push and Set admit only loans that outlive the scope, so the value read
back stays valid after Pop.
O(1); allocates nothing.

### `Root.Pop`

```
export Root[T].Pop(self)
```

Unroots this handle in LIFO order and consumes the linear Root[T]. Panics
(code 8) if popped out of LIFO order. O(1); allocates nothing.

### `Root.Set`

```
export Root[T].Set(&self, v: T into self)
    requires SizeOf[T]() > 0 && SizeOf[T]() <= 8 && AlignOf[T]() <= 8
```

Updates the slab slot's rooted value through an opaque volatile std.rt
helper. v's loans go into self, so they outlive the root.
O(1); allocates nothing.

### `RootScope`

```
export linear mut view struct RootScope
```

RootScope holds an exact shadow-stack of 64-bit GC roots or raw pointers
across chunked contiguous slabs. Call Free (typically `defer rs.Free()`)
once all pushed roots have been popped.

### `RootScope.Free`

```
export RootScope.Free(self)
```

Frees all slab chunks owned by this RootScope. Every Root[T] borrowed
from this scope must already be popped (E0503 if still live).

### `RootScope.Len`

```
export RootScope.Len(&self): int
```

Reports the number of currently live rooted slots across all slabs.
O(1); allocates nothing.

### `RootScope.New`

```
export RootScope.New(): RootScope
```

Allocates a new exact shadow-stack root scope using the default slab chunk
capacity (64 slots).

### `RootScope.NewWithSlab`

```
export RootScope.NewWithSlab(slab_slots: int): RootScope
```

Allocates a new exact shadow-stack root scope whose initial slab chunk
holds slab_slots entries (clamped to 4096). Panics (code 8) when
slab_slots <= 0.

### `RootScope.Push`

```
export RootScope.Push[T: Plain](&self, v: T into self): Root[T] from self
    requires SizeOf[T]() > 0 && SizeOf[T]() <= 8 && AlignOf[T]() <= 8
```

- Flows: The result borrows from self.

Pushes v onto the shadow-stack and returns a linear Root[T] handle
borrowing self. Pair immediately with `defer r.Pop()` so unrooting is
enforced in LIFO order and leaks are rejected at compile time (E0402).
v's loans go into self: a scope from New holds only static loans, so a
reference to a frame value cannot be rooted (E0605).
O(1) amortized; allocates a new slab chunk only when the active slab fills.

### `RootScope.Slabs`

```
export RootScope.Slabs(&self): int
```

Reports the number of contiguous slab chunks currently allocated by this
scope (including at most one retained empty spare slab).
O(1); allocates nothing.

### `RootScope.Visit`

```
export RootScope.Visit(&self, const visitor: fn(mut u64))
```

Visits every live root slot across all slabs in insertion order, allowing
a moving collector to inspect and relocate handles in place. Re-entrant
Visit or Push/Pop during Visit panics (code 8). Called only inside
`unsafe` (E1101): the caller answers for every word the visitor writes
being a valid value of the T its Root reads back.
O(Len()); allocates nothing.

### `StackBounds`

```
export StackBounds(): (lo: uint, hi: uint)
```

The running task's usable stack, [lo, hi). lo is above the guard page
and, on Windows, above the reserve the overflow report keeps; the
task's frames grow down from hi. On a stack that is no task's, such as
a carrier's system stack or the main thread with no task, it is that
thread's stack with its guard area left out. Where the OS gives no
bounds (Linux's main thread), they are the ones start-up recorded for
that stack. It is (0, 0) when no bounds are known: Linux's main thread
before start-up records them, and a foreign thread. O(1) on a task: a
few compares; off a task, one system call and at most 256 loads;
allocates nothing.

### `StackRemaining`

```
export StackRemaining(): uint
```

The bytes left on the running stack above its usable low bound: the
stack pointer less StackBounds' lo, or 0 when the stack is at or past
it or has no known bounds. It is a handful of instructions on a task,
so an interpreter may call it on every call and fail with its own error
before the guard page. O(1); allocates nothing.

### `Stop`

```
export struct Stop
```

A stop token passed to BlockingStop's callback f so a long-running
foreign or blocking loop can observe cancellation or deadline expiry.

### `Stop.Stopped`

```
export Stop.Stopped(&self): bool
```

Reports whether the enclosing BlockingStop call's scope was cancelled or
expired. Safe to call from the pool thread running f. O(1): one atomic
load; allocates nothing.

### `SysErr`

```
export enum SysErr
```

An entry's failure kind (None on success).

Variants:

- `None`
- `NotFound`
- `Exists`
- `Denied`
- `IsDirectory`
- `NotDirectory`
- `NoSpace`
- `InvalidPath`
- `Canceled`
- `Closed`
- `Refused`
- `Reset`
- `AddrInUse`
- `Unreachable`
- `InvalidAddress`
- `Other`
- `Unsupported`

### `TaskIo`

```
export TaskIo(): ?Io
```

The running task's Io, or none off a task. A function called from C
runs as a new task of its runtime, so TaskIo gives it the native Io,
with which it may wait, sleep and do I/O. O(1); allocates nothing.

### `Thread`

```
export Thread(io: Io, f: fn(Io)): Joined
```

Runs f on a new carrier of its own, whose thread runs nothing else. f
gets a full Io pinned to that carrier, as Dedicated's is, on a task
with a 16 MiB stack, as Main has. The carrier ends once f and every task
spawned on it have ended. f runs outside io's scopes: a cancel of the
caller's scope does not reach it, only Join. A library cannot stop
until Join succeeds, even if the worker has already returned.

With a Sim's or another non-native Io, f runs on the calling task, with
io, before Thread returns, as Blocking's f does; so it does with a
wrapping Io over a dedicated one, such as std.sim's Recorder.

Panics (code 8) when all 256 carrier records are in use or the OS
refuses the thread. A spawn through f's Io after the carrier ended
panics (code 8). O(1) system calls; takes a 16 MiB task slot, waiting
for one as a spawn does, and reserves an 8 MiB system stack.

### `ThreadId`

```
export ThreadId(): u64
```

Returns the calling OS thread's identifier. O(1); allocates nothing.

### `ThreadUnavailable`

```
export error ThreadUnavailable
```

No carrier record, task slot or OS thread was available for TryThread.

### `TryThread`

```
export TryThread(io: Io, f: fn(Io)): ThreadUnavailable!Joined
```

- Errors: ThreadUnavailable

Starts a worker with the same pinning, cancellation and join rules as
Thread. On native Io it tries once for a task slot. If a carrier record,
slot or OS thread is unavailable, fails with ThreadUnavailable. In that
case f did not run and there is nothing to join. On a non-native Io it
runs f inline and returns a handle that must still be joined.
O(1) system calls. A native worker takes a 16 MiB task slot and reserves
an 8 MiB system stack.

### `Unlikely`

```
export Unlikely(cond: bool): bool
```

Hints that `cond` is usually false and returns `cond` unchanged. Lowers
inline to `llvm.expect.i1`; no-op at compile time. O(1); allocates nothing.

### `Unsupported`

```
export error Unsupported
```

The target or Io does not support the operation (WriteDump outside Windows,
or Ready outside Linux/macOS native I/O).

### `Waker`

```
export struct Waker
```

A wake that a task waits for and any thread may give, a foreign one
included. It is one word, so it may live in a `var` global or in memory
a C library holds a pointer to. A Wake before the Wait is kept: the
next Wait returns at once and consumes it.

### `Waker.New`

```
export Waker.New(): Waker
```

A Waker with no wake pending. O(1); allocates nothing.

### `Waker.Wait`

```
export Waker.Wait(&self, io: Io): Canceled!void
```

- Errors: Canceled

Waits until a Wake, then consumes it; returns at once when one is
pending. It may return early, as a wait on an atomic word does, so the
caller rechecks what it waits for. Fails with Canceled when io's scope
is or becomes cancelled. Off a task it is panic 16. O(1) besides the
wait; allocates nothing.

### `Waker.Wake`

```
export Waker.Wake(&self)
```

Gives the wake: wakes the task waiting on it, or keeps the wake for the
next Wait. It may be called from any thread, a foreign one included,
and needs no Io. O(1); allocates nothing.

### `WithExternalStack`

```
export WithExternalStack(lo: uint, hi: uint, const body: fn())
```

Runs body with [lo, hi) registered as the task's custom external stack
and guarantees Leave on exit.
O(1) registration overhead; allocates nothing.

### `WithForeignThread`

```
export WithForeignThread[T: Share, C: Plain](
    arg: &T,
    ctx: C,
    foreign_entry: fn(&T),
    local_body: fn(&T, C),
): bool
```

Runs `foreign_entry(arg)` on a fresh OS thread outside the Mk task
scheduler concurrently with `local_body(arg, ctx)` on the calling thread,
joining the OS thread before returning. Returns `false` if the OS refused
to create the thread (in which case `local_body` is not called).

### `WordRoot`

```
export linear mut view struct WordRoot
```

WordRoot is a linear mutable view onto one live `u64` shadow-stack slot
inside a `WordRootScope`. Every pushed handle must be consumed via `Pop`
(`defer r.Pop()`) in LIFO order.

### `WordRoot.Get`

```
export WordRoot.Get(&self): u64
```

Reads the current `u64` word from its slab slot through a volatile load so
the optimizer never caches a stale handle across a GC safepoint.

### `WordRoot.Pop`

```
export WordRoot.Pop(self)
```

Unroots this handle in LIFO order and consumes the linear `WordRoot`.
Panics (code 8) if popped out of LIFO order.

### `WordRoot.Set`

```
export WordRoot.Set(&self, v: u64)
```

Updates the slab slot's `u64` word through a volatile store.

### `WordRootScope`

```
export linear mut view struct WordRootScope
```

WordRootScope holds an exact shadow-stack of raw 64-bit `u64` words across
chunked contiguous slabs. Because every slot holds only a `u64` (never a
raw pointer or type with bit invariants), `WordRootScope.Visit` is safe to
call without `unsafe`. Call `Free` once all pushed `WordRoot` handles have
been popped.

### `WordRootScope.Free`

```
export WordRootScope.Free(self)
```

Frees all slab chunks owned by this `WordRootScope`. Every `WordRoot`
borrowed from this scope must already be popped.

### `WordRootScope.Len`

```
export WordRootScope.Len(&self): int
```

Reports the number of currently live rooted words across all slabs.
O(1); allocates nothing.

### `WordRootScope.New`

```
export WordRootScope.New(): WordRootScope
```

Allocates a new `u64`-only shadow-stack root scope using the default slab
chunk capacity (64 slots).

### `WordRootScope.NewWithSlab`

```
export WordRootScope.NewWithSlab(slab_slots: int): WordRootScope
```

Allocates a new `u64`-only shadow-stack root scope whose initial slab chunk
holds `slab_slots` entries (clamped to 4096). Panics (code 8) when
`slab_slots <= 0`.

### `WordRootScope.Push`

```
export WordRootScope.Push(&self, v: u64): WordRoot from self
```

- Flows: The result borrows from self.

Pushes `v` onto the shadow-stack and returns a linear `WordRoot` borrowing
`self`. Pair with `defer r.Pop()` for LIFO unrooting.

### `WordRootScope.Slabs`

```
export WordRootScope.Slabs(&self): int
```

Reports the number of contiguous slab chunks currently allocated by this
scope (including at most one retained empty spare slab).
O(1); allocates nothing.

### `WordRootScope.Visit`

```
export WordRootScope.Visit(&self, const visitor: fn(mut u64))
```

Visits every live `u64` slot across all slabs in insertion order, allowing
a moving collector to inspect and update word handles in place without
`unsafe`. Re-entrant `Visit` or `Push`/`Pop` during `Visit` panics (code 8).
O(Len()); allocates nothing.

### `WriteDump`

```
export WriteDump(path: str): Error!void
```

- Errors: Error (OsError(code: i64), Unsupported)

Writes a crash dump of this process to path, which is created or
truncated. On Windows the dump is a minidump that a debugger opens:
every thread's stack and registers, and the list of loaded modules.
It runs on the calling stack and needs a few pages of it; the other
threads are suspended while they are read.

Fails with Unsupported on every target but Windows, and on Windows
when dbghelp.dll cannot be loaded; with OsError and the OS's code when
the file cannot be written. O(the process's threads and modules);
allocates nothing of its own.

### `YieldIfNeeded`

```
export YieldIfNeeded(io: Io): Canceled!void
```

- Errors: Canceled

Yields the calling task to the scheduler if its carrier's cooperative-yield
flag is set, runnable sibling tasks are waiting, a timer is due, or poller
work waits with no idle carrier. Fails with Canceled when io's scope is
cancelled. Off a task stack or on a non-native Io it checks cancellation
and returns without switching. O(1) when no yield is needed; allocates
nothing.

<!-- api:end -->
