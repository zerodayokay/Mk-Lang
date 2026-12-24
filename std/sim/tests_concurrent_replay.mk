// Why: concurrent tasks whose Io calls overlap complete out of start order,
// so concurrent recording and barrier-ordered replay must be proven exact
// across repeated runs, mixed TCP/timer/file interleavings, task tagging and
// diverged-program deadlock detection.
//
// What: the SIM-Tape-Concurrent* test blocks covering slow/fast reverse
// completion order across 100 replays, live and simulated recordings,
// concurrent TCP + timer + file interleaving, TagTask stability across
// reversed spawn order, OpEvent inspection, and fast ReplayDiverged failure.
//
// How: each block records under Recorder.NewWith with ordered_concurrent = true,
// inspects OpEvent fields via Replayer.Events, and replays under
// Replayer.WithOrderedReplay or Replayer.NewWith.

import std.atomic
import std.core
import std.fs
import std.net
import std.time

const TagA: u32 = 0x41
const TagB: u32 = 0x42
const TagC: u32 = 0x43
const TagClient: u8 = 0x43
const TagFile: u8 = 0x46
const TagServer: u8 = 0x53

// OrderLog records two task completions purely in shared memory (no Io call
// after Sleep), proving the OTaskEnd completion barrier orders post-op code.
struct OrderLog {
    pos: atomic.Atomic[u32]
    first: atomic.Atomic[u32]
    second: atomic.Atomic[u32]
}

OrderLog.New(): OrderLog {
    return Zero[OrderLog]()
}

OrderLog.Push(&self, tag: u32) {
    idx := self.pos.FetchAdd(1, atomic.AcqRel)
    if idx == 0 {
        self.first.Store(tag, atomic.Release)
    } else if idx == 1 {
        self.second.Store(tag, atomic.Release)
    }
}

// SlowTask sleeps 50 ms then records tag into log.
SlowTask(io: Io, log: &OrderLog, tag: u32) {
    io.Sleep(time.Millis(50)) else return
    log.Push(tag)
}

// FastTask sleeps 5 ms then records tag into log.
FastTask(io: Io, log: &OrderLog, tag: u32) {
    io.Sleep(time.Millis(5)) else return
    log.Push(tag)
}

// RunOverlap spawns SlowTask ("A") first and FastTask ("B") second under io,
// returning the two observed completion tags.
RunOverlap(io: Io): (a: u32, b: u32) {
    log := OrderLog.New()
    scope s := io.Scope() {
        s.go SlowTask(io, &log, TagA)
        s.go FastTask(io, &log, TagB)
    }
    return (a: log.first.Load(atomic.Acquire), b: log.second.Load(atomic.Acquire))
}

test "SIM-Tape-Concurrent-ReverseOrder overlapping slow-A and fast-B recorded on Sim replay bit-identically B-then-A across 100 runs" (sys: &System) {
    var sim_world := try Sim.New(sys.arena, 17)
    defer sim_world.Free()
    var ro := DefaultRecordOptions
    ro.ordered_concurrent = true
    var rec := try Recorder.NewWith(sim_world.Io(), ro)
    onerr rec.Free()
    recorded := RunOverlap(rec.Io())
    log := try rec.Log(sys.arena)
    rec.Free()

    Assert(recorded.a == TagB && recorded.b == TagA)

    // Verify OpEvent metadata on the recorded concurrent trace.
    var inspect := try Replayer.WithOrderedReplay(log)
    onerr inspect.Free()
    evs := try inspect.Events(sys.arena)
    inspect.Free()
    Assert(evs.Len() == 2)
    Assert(evs[0].op == OSleep && evs[1].op == OSleep)
    Assert(evs[0].task_key != evs[1].task_key)
    Assert(evs[0].op_id != evs[1].op_id && evs[0].op_id > 0 && evs[1].op_id > 0)
    Assert(evs[0].complete_seq < evs[1].complete_seq)

    // Replay 100 consecutive times and verify exact B-then-A completion order.
    for _ in 0..100 {
        var rp := try Replayer.WithOrderedReplay(log)
        defer rp.Free()
        got := RunOverlap(rp.Io())
        Assert(got.a == TagB && got.b == TagA)
        Assert(!rp.Diverged())
        Assert(rp.Done())
        var check_ok := true
        rp.Check() else {
            check_ok = false
        }
        Assert(check_ok)
    }
}

// LiveRecordings bounds how many live recordings LiveOverlap makes. The clock
// alone orders the two sleeps, so on a busy machine a recording can miss the
// overlap; twenty misses in a row are a fault and no accident.
const LiveRecordings: int = 20

// OverlapReplays is how often LiveOverlap replays the recording of the overlap,
// and OtherReplays how often it replays one with another order.
const OverlapReplays: int = 25
const OtherReplays: int = 3

// StartedOps returns how many operations rec has numbered so far. An operation
// gets its op_id and its start_seq in one step, when it enters rec.
StartedOps(rec: &Recorder): u64 {
    LockSlot(rec.slot)
    var n: u64 = 0
    var ids: u64 = 0
    unsafe "the recorder owns its tape, alive until Free" {
        n = (*rec.t).next_start_seq
        ids = (*rec.t).next_op_id
    }
    UnlockSlot(rec.slot)
    Assert(n == ids)
    return n
}

// RecordLive records SlowTask ("A") and FastTask ("B") on native, and returns
// the log in a with the order in which the two pushed their tags. B is spawned
// once rec has numbered A's sleep, so A starts first on any machine.
RecordLive(native: Io, a: &Arena into a): OutOfMemory!(log: []u8, order: u64) from a {
    var ro := DefaultRecordOptions
    ro.ordered_concurrent = true
    var rec := try Recorder.NewWith(native, ro)
    defer rec.Free()
    ord := OrderLog.New()
    io := rec.Io()
    scope s := io.Scope() {
        s.go SlowTask(io, &ord, TagA)
        for StartedOps(&rec) == 0 {
            native.Sleep(time.Millis(1)) else break
        }
        s.go FastTask(io, &ord, TagB)
    }
    log := try rec.Log(a)
    return (log: log, order: PackOrder(&ord))
}

// EnterSlowTask raises entered, then does what SlowTask does.
EnterSlowTask(io: Io, log: &OrderLog, tag: u32, entered: &atomic.Atomic[u32]) {
    entered.Store(1, atomic.Release)
    SlowTask(io, log, tag)
}

// LateFastTask does what FastTask does, 5 ms after entered was raised.
LateFastTask(io: Io, native: Io, log: &OrderLog, tag: u32, entered: &atomic.Atomic[u32]) {
    for entered.Load(atomic.Acquire) == 0 {
        native.Sleep(time.Millis(1)) else break
    }
    native.Sleep(time.Millis(5)) else {}
    FastTask(io, log, tag)
}

// RunSlowAsksFirst is RunOverlap with "A" at its sleep before "B" is at its
// own, so a replay that ignores the recorded order lets "A" end first.
RunSlowAsksFirst(io: Io, native: Io): u64 {
    ord := OrderLog.New()
    entered := atomic.Atomic[u32].New(0)
    scope s := io.Scope() {
        s.go EnterSlowTask(io, &ord, TagA, &entered)
        s.go LateFastTask(io, native, &ord, TagB, &entered)
    }
    return PackOrder(&ord)
}

// RecordedEvents returns the events of log in completion order.
RecordedEvents(log: []u8, a: &Arena into a): OutOfMemory![]OpEvent from a {
    var inspect := try Replayer.WithOrderedReplay(log)
    defer inspect.Free()
    return try inspect.Events(a)
}

// LiveRound makes one live recording, checks that its replays repeat it, and
// returns whether B, which starts second, completed first.
LiveRound(native: Io, a: &Arena): OutOfMemory!bool {
    live := try RecordLive(native, a)
    evs := try RecordedEvents(live.log, a)
    Assert(evs.Len() == 2)
    Assert(evs[0].op == OSleep && evs[1].op == OSleep)
    Assert(evs[0].complete_seq < evs[1].complete_seq)

    // The scope's first task is A and its second is B, whatever the clock did.
    key_a := DeriveTaskKey(RootTaskKey, 1)
    key_b := DeriveTaskKey(RootTaskKey, 2)
    b_first := evs[0].task_key == key_b
    at_a := if b_first { 1 } else { 0 }
    at_b := 1 - at_a
    Assert(evs[at_a].task_key == key_a && evs[at_b].task_key == key_b)
    Assert(evs[at_a].start_seq < evs[at_b].start_seq)
    want := if b_first { (u64(TagB) << 8) | u64(TagA) } else { (u64(TagA) << 8) | u64(TagB) }

    // A task's end takes a sequence number too. Without one between the two
    // sleeps, both sleeps completed before either task ended, so nothing in
    // the recording orders the pushes.
    ordered := evs[1].complete_seq - evs[0].complete_seq > 1
    Assert(!ordered || live.order == want)

    overlap := ordered && b_first
    replays := if overlap { OverlapReplays } else { OtherReplays }
    for _ in 0..replays {
        var rp := try Replayer.WithOrderedReplay(live.log)
        defer rp.Free()
        got := RunOverlap(rp.Io())
        Assert(!rp.Diverged())
        Assert(rp.Done())
        if ordered {
            Assert((u64(got.a) << 8) | u64(got.b) == want)
        } else {
            Assert(got.a != 0 && got.b != 0 && got.a != got.b)
        }
    }
    if overlap {
        // "A" waits at the barrier for "B", which a busy machine may delay. If
        // the wake-up is lost, "A" goes on after the timeout and the replay
        // still comes out right, so only the time it took shows the fault. The
        // timeout stays below mk test's limit of 60 s for one block.
        var rpo := DefaultReplayOptions
        rpo.barrier_timeout = time.Seconds(20)
        var rp := try Replayer.NewWith(live.log, rpo)
        defer rp.Free()
        t0 := time.Now(native)
        Assert(RunSlowAsksFirst(rp.Io(), native) == want)
        Assert(time.Now(native).Since(t0).Nanos() < rpo.barrier_timeout.Nanos())
        Assert(!rp.Diverged())
        Assert(rp.Done())
    }
    return overlap
}

test "SIM-Tape-Concurrent-LiveOverlap overlapping slow-A and fast-B recorded on live native Io replay bit-identically B-then-A across 25 runs" (sys: &System) {
    var saw_overlap := false
    for _ in 0..LiveRecordings {
        var sub := try sys.arena.Sub()
        defer sub.Free()
        if try LiveRound(sys.io, &sub) {
            saw_overlap = true
            break
        }
    }
    Assert(saw_overlap)
}

// ReadExact reads exactly want bytes from stream s, handling short TCP reads.
ReadExact(s: &net.Stream, io: Io, out: mut []u8, want: int): int {
    var got := 0
    for got < want {
        k := s.Read(io, mut out[got..want]) else return got
        if k == 0 {
            return got
        }
        got += k
    }
    return got
}

// MixedServer accepts one TCP connection, echoes 8 bytes, and logs step.
MixedServer(l: &net.Listener, io: Io, m: &Mutex[HeapList[u8]], h: &Heap) {
    conn := l.Accept(io) else return
    defer conn.Close()
    var buf: [8]u8 = [0; 8]
    n := ReadExact(&conn, io, mut buf, 8)
    if n != 8 {
        return
    }
    conn.WriteAll(io, buf[0..n]) else return
    var g := m.Lock(io.NoCancel()) else return
    g.Mut().Push(h.Alloc(), TagServer) else {}
    g.Unlock()
}

// MixedClient dials addr, sends 8 bytes, reads all 8 echoed bytes, and logs step.
MixedClient(io: Io, addr: str, out: &Mutex[HeapList[u8]], h: &Heap) {
    c := net.Dial(io, addr) else return
    defer c.Close()
    c.WriteAll(io, "ping-tcp".AsBytes()) else return
    var buf: [8]u8 = [0; 8]
    n := ReadExact(&c, io, mut buf, 8)
    var g := out.Lock(io.NoCancel()) else return
    g.Mut().Push(h.Alloc(), TagClient) else {}
    g.Mut().Extend(h.Alloc(), buf[0..n]) else {}
    g.Unlock()
}

// MixedFileTimer sleeps, reads a file, and logs its bytes.
MixedFileTimer(io: Io, out: &Mutex[HeapList[u8]], h: &Heap) {
    io.Sleep(time.Millis(2)) else return
    var a := Arena.New(h) else return
    defer a.Free()
    data := fs.ReadBytes(&a, io, "cfg.txt") else return
    var g := out.Lock(io.NoCancel()) else return
    g.Mut().Push(h.Alloc(), TagFile) else {}
    g.Mut().Extend(h.Alloc(), data) else {}
    g.Unlock()
}

// RunMixed runs concurrent TCP + timer + file read under io and returns the
// concatenated trace output.
RunMixed(h: &Heap, a: &Arena, io: Io): OutOfMemory|net.Error|fs.Error![]u8 from a {
    try fs.WriteAll(io, "cfg.txt", "v1".AsBytes())
    l := try net.Listen(io, "127.0.0.1:9123")
    defer l.Close()
    var trace := Mutex[HeapList[u8]].New(HeapList[u8].New(h.Alloc()))
    scope s := io.Scope() {
        s.go MixedServer(&l, io, &trace, h)
        s.go MixedClient(io, "127.0.0.1:9123", &trace, h)
        s.go MixedFileTimer(io, &trace, h)
    }
    var list := trace.Into()
    out := a.Slice[u8](list.Len()) else e {
        list.Free(h.Alloc())
        fail e
    }
    out.CopyFrom(list.Items())
    list.Free(h.Alloc())
    return out[..]
}

test "SIM-Tape-Concurrent-MixedTcpTimerFile multi-op concurrent TCP, timer and file read interleaving replays identically across 20 runs" (sys: &System) {
    var sim_world := try Sim.New(sys.arena, 42)
    defer sim_world.Free()
    var ro := DefaultRecordOptions
    ro.ordered_concurrent = true
    var rec := try Recorder.NewWith(sim_world.Io(), ro)
    onerr rec.Free()
    want := try RunMixed(sys.heap, sys.arena, rec.Io())
    log := try rec.Log(sys.arena)
    rec.Free()

    Assert(want.Len() == 13)

    // Verify causal parent_op_id linkage exists for spawned tasks.
    var inspect := try Replayer.WithOrderedReplay(log)
    onerr inspect.Free()
    evs := try inspect.Events(sys.arena)
    inspect.Free()
    var saw_parent := false
    for ev in evs {
        if ev.parent_op_id > 0 {
            saw_parent = true
        }
    }
    Assert(saw_parent)

    for _ in 0..20 {
        var sub := try sys.arena.Sub()
        defer sub.Free()
        var rp := try Replayer.WithOrderedReplay(log)
        defer rp.Free()
        got := try RunMixed(sys.heap, &sub, rp.Io())
        Assert(got.Len() == want.Len())
        for i in 0..want.Len() {
            Assert(got[i] == want[i])
        }
        Assert(!rp.Diverged())
        Assert(rp.Done())
    }
}

// TaggedWorker tags itself before sleeping and writing its marker.
TaggedWorker(io: Io, label: str, ms: i64, ord: &OrderLog, tag: u32) {
    TagTask(io, label)
    io.Sleep(time.Millis(ms)) else return
    ord.Push(tag)
}

test "SIM-Tape-Concurrent-TagTask explicit task tags replay identically even when spawn order is reversed" (sys: &System) {
    var sim_world := try Sim.New(sys.arena, 99)
    defer sim_world.Free()
    var ro := DefaultRecordOptions
    ro.ordered_concurrent = true
    var rec := try Recorder.NewWith(sim_world.Io(), ro)
    onerr rec.Free()
    ord1 := OrderLog.New()
    io1 := rec.Io()
    scope s := io1.Scope() {
        s.go TaggedWorker(io1, "req-alpha", 40, &ord1, TagA)
        s.go TaggedWorker(io1, "req-beta", 5, &ord1, TagB)
    }
    Assert(ord1.first.Load(atomic.Acquire) == TagB && ord1.second.Load(atomic.Acquire) == TagA)
    log := try rec.Log(sys.arena)
    rec.Free()

    // Replay spawning req-beta FIRST and req-alpha SECOND (reversed spawn order).
    for _ in 0..20 {
        var rp := try Replayer.WithOrderedReplay(log)
        defer rp.Free()
        ord2 := OrderLog.New()
        io2 := rp.Io()
        scope s := io2.Scope() {
            s.go TaggedWorker(io2, "req-beta", 5, &ord2, TagB)
            s.go TaggedWorker(io2, "req-alpha", 40, &ord2, TagA)
        }
        Assert(ord2.first.Load(atomic.Acquire) == TagB && ord2.second.Load(atomic.Acquire) == TagA)
        Assert(!rp.Diverged())
        Assert(rp.Done())
    }
}

// DivergedEarlyExit returns without executing its recorded sleep.
DivergedEarlyExit(io: Io) {
    _ = io
}

// DivergedWrongOp sleeps for a different duration than recorded.
DivergedWrongOp(io: Io) {
    io.Sleep(time.Millis(999)) else return
}

// DivergedDeadlock blocks on ch waiting for another task that is parked at the barrier.
DivergedDeadlock(io: Io, ch: &Chan[int]) {
    _ = ch.Recv(io) else return
}

test "SIM-Tape-Concurrent-DivergedFailsFast diverged replay programs fail fast with ReplayDiverged instead of deadlocking" (sys: &System) {
    var sim_world := try Sim.New(sys.arena, 23)
    defer sim_world.Free()
    var ro := DefaultRecordOptions
    ro.ordered_concurrent = true
    var rec := try Recorder.NewWith(sim_world.Io(), ro)
    onerr rec.Free()
    _ = RunOverlap(rec.Io())
    log := try rec.Log(sys.arena)
    rec.Free()

    // Case 1: Task B exits early without calling its recorded Sleep -> immediate divergence.
    var rpo := DefaultReplayOptions
    rpo.barrier_timeout = time.Millis(100)
    var rp1 := try Replayer.NewWith(log, rpo)
    defer rp1.Free()
    ord1 := OrderLog.New()
    t0 := time.Now(sys.io)
    scope s := rp1.Io().Scope() {
        s.go SlowTask(rp1.Io(), &ord1, TagA)
        s.go DivergedEarlyExit(rp1.Io())
    }
    Assert(time.Now(sys.io).Since(t0).Nanos() < 5_000_000_000)
    Assert(rp1.Diverged())
    Assert(!rp1.Done())
    var got_err1 := false
    rp1.Check() else {
        got_err1 = true
    }
    Assert(got_err1)

    // Case 2: Task B issues a mismatched op duration -> immediate divergence.
    var rp2 := try Replayer.NewWith(log, rpo)
    defer rp2.Free()
    ord2 := OrderLog.New()
    scope s := rp2.Io().Scope() {
        s.go SlowTask(rp2.Io(), &ord2, TagA)
        s.go DivergedWrongOp(rp2.Io())
    }
    Assert(rp2.Diverged())
    var got_err2 := false
    rp2.Check() else {
        got_err2 = true
    }
    Assert(got_err2)

    // Case 3: Task B stalls on a channel while Task A waits at barrier -> barrier_timeout fails fast.
    a := sys.heap.Alloc()
    ch := try Chan[int].New(a, 1)
    defer ch.Free(a)
    var rp3 := try Replayer.NewWith(log, rpo)
    defer rp3.Free()
    ord3 := OrderLog.New()
    t1 := time.Now(sys.io)
    scope s := rp3.Io().Scope() {
        s.go SlowTask(rp3.Io(), &ord3, TagA)
        s.go DivergedDeadlock(rp3.Io(), &ch)
        // Wait until rp3 diverges via barrier_timeout, then release channel so scope exits cleanly.
        for !rp3.Diverged() {
            sys.io.Sleep(time.Millis(10)) else break
        }
        ch.Send(sys.io, 1) else {}
    }
    Assert(time.Now(sys.io).Since(t1).Nanos() < 5_000_000_000)
    Assert(rp3.Diverged())
    var got_err3 := false
    rp3.Check() else {
        got_err3 = true
    }
    Assert(got_err3)
}

// ChildDeadlineTask arms a scope deadline on a child task (task_key >= 2) and
// waits past it so OFire is logged with the child's hashed arm number.
ChildDeadlineTask(io: Io, ord: &OrderLog, tag: u32, expired: &atomic.Atomic[u32]) {
    scope inner := io.Scope() {
        inner.CancelAfter(time.Millis(15))
        io.Sleep(time.Millis(50)) else {}
        if inner.Expired() {
            _ = expired.FetchAdd(1, atomic.AcqRel)
        }
    }
    ord.Push(tag)
}

// PackOrder encodes OrderLog's first two tags into a single u64.
PackOrder(ord: &OrderLog): u64 {
    return (u64(ord.first.Load(atomic.Acquire)) << 8) | u64(ord.second.Load(atomic.Acquire))
}

RunChildDeadlines(io: Io): (ord: u64, expired: u32) {
    ord := OrderLog.New()
    expired := atomic.Atomic[u32].New(0)
    scope s := io.Scope() {
        s.go ChildDeadlineTask(io, &ord, TagA, &expired)
        s.go FastTask(io, &ord, TagB)
    }
    return (ord: PackOrder(&ord), expired: expired.Load(atomic.Acquire))
}

// WriteU64Le writes v in little-endian at dst[off..off+8].
WriteU64Le(dst: mut []u8, off: int, v: u64) {
    for k in 0..8 {
        dst[off + k] = Trunc[u8](v >> Trunc[u64](k * 8))
    }
}

test "SIM-Tape-Concurrent-ChildDeadlinesAndCraftedTraces bit-63 deadline arm numbers and crafted v2 traces never panic" (sys: &System) {
    // Part 1: child task (task_key = 2) deadline fire + concurrent replay.
    var sim_world := try Sim.New(sys.arena, 31)
    defer sim_world.Free()
    var ro := DefaultRecordOptions
    ro.ordered_concurrent = true
    var rec := try Recorder.NewWith(sim_world.Io(), ro)
    onerr rec.Free()
    want := RunChildDeadlines(rec.Io())
    Assert(want.ord == (u64(TagB) << 8) | u64(TagA))
    Assert(want.expired == 1)
    log := try rec.Log(sys.arena)
    rec.Free()

    for _ in 0..10 {
        var rp := try Replayer.New(log)
        defer rp.Free()
        got := RunChildDeadlines(rp.Io())
        Assert(got.ord == want.ord)
        Assert(got.expired == 1)
        Assert(!rp.Diverged())
        Assert(rp.Done())
        try rp.Check()
    }

    // Part 2: crafted v2 trace with bit-63 OFire value -> diverges cleanly, no panic.
    var crafted_fire: [89]u8 = [0; 89]
    for i in 0..ConcurrentMagicLen {
        crafted_fire[i] = ConcurrentMagic[i]
    }
    crafted_fire[8] = OFire
    WriteU64Le(mut crafted_fire, 9, FireDigest)
    WriteU64Le(mut crafted_fire, 17, 0x8000_0000_0000_0001)
    WriteU64Le(mut crafted_fire, 25, u64(u32(core.SysErr.None)))
    WriteU64Le(mut crafted_fire, 33, 0)
    WriteU64Le(mut crafted_fire, 41, 0)
    WriteU64Le(mut crafted_fire, 49, 1)
    WriteU64Le(mut crafted_fire, 57, 0)
    WriteU64Le(mut crafted_fire, 65, 0)
    WriteU64Le(mut crafted_fire, 73, 1)
    WriteU64Le(mut crafted_fire, 81, 1)
    var rp_fire := try Replayer.New(&crafted_fire)
    defer rp_fire.Free()
    rp_fire.Io().Sleep(time.Millis(1)) else {}
    Assert(rp_fire.Diverged())

    // Part 3: crafted v2 trace with negative HNew (OOpen) handle value -> diverges cleanly, no panic.
    var crafted_open: [89]u8 = [0; 89]
    for i in 0..ConcurrentMagicLen {
        crafted_open[i] = ConcurrentMagic[i]
    }
    crafted_open[8] = OOpen
    open_d := FnvU64(FnvI(Digest(FnvSeed, "bad.txt".AsBytes()), 0), 0)
    WriteU64Le(mut crafted_open, 9, open_d)
    WriteU64Le(mut crafted_open, 17, 0xFFFF_FFFF_FFFF_FFD6)
    WriteU64Le(mut crafted_open, 25, u64(u32(core.SysErr.None)))
    WriteU64Le(mut crafted_open, 33, 0)
    WriteU64Le(mut crafted_open, 41, 0)
    WriteU64Le(mut crafted_open, 49, 1)
    WriteU64Le(mut crafted_open, 57, RootTaskKey)
    WriteU64Le(mut crafted_open, 65, 0)
    WriteU64Le(mut crafted_open, 73, 1)
    WriteU64Le(mut crafted_open, 81, 1)
    var rp_open := try Replayer.New(&crafted_open)
    defer rp_open.Free()
    var open_failed := false
    match fs.Open(rp_open.Io(), "bad.txt") {
        ok(f) { f.Abandon() }
        err(_) { open_failed = true }
    }
    Assert(open_failed)
    Assert(rp_open.Diverged())
}

// CancelWaiter sleeps in a scope cancelled by a sibling while parked at the barrier.
CancelWaiter(io: Io, entered: &atomic.Atomic[u32], ord: &OrderLog) {
    entered.Store(1, atomic.Release)
    io.Sleep(time.Millis(50)) else {}
    ord.Push(TagA)
}

// CancelDriver finishes a fast op, cancels the scope, then runs an immediate
// NoCancel clock read (logged before CancelWaiter resumes on Sim) and a follow-up sleep.
CancelDriver(
    io: Io,
    native_io: Io,
    entered: &atomic.Atomic[u32],
    wait_enter: bool,
    victim: &Scope,
    ord: &OrderLog,
) {
    if wait_enter {
        for entered.Load(atomic.Acquire) == 0 {
            native_io.Sleep(time.Millis(1)) else break
        }
        native_io.Sleep(time.Millis(5)) else {}
    }
    io.Sleep(time.Millis(5)) else return
    ord.Push(TagB)
    victim.Cancel()
    _ = time.Now(io.NoCancel())
    if wait_enter {
        // Give CancelWaiter a chance to observe victim.Cancel() while still parked at barrier.
        native_io.Sleep(time.Millis(5)) else {}
    }
    io.NoCancel().Sleep(time.Millis(10)) else return
    ord.Push(TagC)
}

RunExplicitCancelOverlap(io: Io, native_io: Io, wait_enter: bool): u64 {
    ord := OrderLog.New()
    entered := atomic.Atomic[u32].New(0)
    scope victim := io.Scope() {
        victim.go CancelWaiter(io, &entered, &ord)
        victim.go CancelDriver(io, native_io, &entered, wait_enter, &victim, &ord)
    }
    return PackOrder(&ord)
}

test "SIM-Tape-Concurrent-CancelledBarrierTask cancelled or deadline-expired tasks still consume their recorded events" (sys: &System) {
    // Case 1: explicit Scope.Cancel from sibling task while waiter is parked at barrier.
    var sim1 := try Sim.New(sys.arena, 37)
    defer sim1.Free()
    var ro := DefaultRecordOptions
    ro.ordered_concurrent = true
    var rec1 := try Recorder.NewWith(sim1.Io(), ro)
    onerr rec1.Free()
    want1 := RunExplicitCancelOverlap(rec1.Io(), sys.io, false)
    log1 := try rec1.Log(sys.arena)
    rec1.Free()

    for _ in 0..20 {
        var rp := try Replayer.New(log1)
        defer rp.Free()
        got := RunExplicitCancelOverlap(rp.Io(), sys.io, true)
        Assert(got == want1)
        Assert(!rp.Diverged())
        Assert(rp.Done())
        try rp.Check()
    }
}

DupTagWorker(io: Io, delay_ms: i64, ord: &OrderLog, tag: u32) {
    TagTask(io, "worker")
    io.Sleep(time.Millis(delay_ms)) else return
    ord.Push(tag)
}

RunDupTagWorkers(io: Io, reverse_spawn: bool): u64 {
    ord := OrderLog.New()
    scope s := io.Scope() {
        if reverse_spawn {
            s.go DupTagWorker(io, 5, &ord, TagB)
            s.go DupTagWorker(io, 50, &ord, TagA)
        } else {
            s.go DupTagWorker(io, 50, &ord, TagA)
            s.go DupTagWorker(io, 5, &ord, TagB)
        }
    }
    return PackOrder(&ord)
}

test "SIM-Tape-Concurrent-DuplicateTagTask two concurrent tasks with identical TagTask label record and replay cleanly" (sys: &System) {
    var sim_world := try Sim.New(sys.arena, 41)
    defer sim_world.Free()
    var ro := DefaultRecordOptions
    ro.ordered_concurrent = true
    var rec := try Recorder.NewWith(sim_world.Io(), ro)
    onerr rec.Free()
    want := RunDupTagWorkers(rec.Io(), false)
    Assert(want == (u64(TagB) << 8) | u64(TagA))
    log := try rec.Log(sys.arena)
    rec.Free()

    for round in 0..40 {
        var rp := try Replayer.New(log)
        defer rp.Free()
        got := RunDupTagWorkers(rp.Io(), round % 2 == 1)
        Assert(got == want)
        Assert(!rp.Diverged())
        Assert(rp.Done())
        try rp.Check()
    }
}
