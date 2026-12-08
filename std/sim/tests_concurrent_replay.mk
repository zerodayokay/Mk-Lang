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
import std.fs
import std.net
import std.time

const TagA: u32 = 0x41
const TagB: u32 = 0x42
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
    return OrderLog(pos: atomic.Atomic[u32].New(0), first: atomic.Atomic[u32].New(0),
        second: atomic.Atomic[u32].New(0))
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
    io.Sleep(time.Millis(50)) else {
        return
    }
    log.Push(tag)
}

// FastTask sleeps 5 ms then records tag into log.
FastTask(io: Io, log: &OrderLog, tag: u32) {
    io.Sleep(time.Millis(5)) else {
        return
    }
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

test "SIM-Tape-Concurrent-LiveOverlap overlapping slow-A and fast-B recorded on live native Io replay bit-identically B-then-A across 25 runs" (sys: &System) {
    var ro := DefaultRecordOptions
    ro.ordered_concurrent = true
    var rec := try Recorder.NewWith(sys.io, ro)
    onerr rec.Free()
    // Start SlowTask first with a brief head start so start_seq(A) < start_seq(B)
    // while complete_seq(B) < complete_seq(A) on real wall-clock timers.
    ord := OrderLog.New()
    io := rec.Io()
    scope s := io.Scope() {
        s.go SlowTask(io, &ord, TagA)
        sys.io.Sleep(time.Millis(5)) else {}
        s.go FastTask(io, &ord, TagB)
    }
    Assert(ord.first.Load(atomic.Acquire) == TagB && ord.second.Load(atomic.Acquire) == TagA)
    log := try rec.Log(sys.arena)
    rec.Free()

    var inspect := try Replayer.WithOrderedReplay(log)
    onerr inspect.Free()
    evs := try inspect.Events(sys.arena)
    inspect.Free()
    Assert(evs.Len() == 2)
    Assert(evs[0].start_seq > evs[1].start_seq)
    Assert(evs[0].complete_seq < evs[1].complete_seq)

    for _ in 0..25 {
        var rp := try Replayer.WithOrderedReplay(log)
        defer rp.Free()
        got := RunOverlap(rp.Io())
        Assert(got.a == TagB && got.b == TagA)
        Assert(!rp.Diverged())
        Assert(rp.Done())
    }
}

// ReadExact reads exactly want bytes from stream s, handling short TCP reads.
ReadExact(s: &net.Stream, io: Io, out: mut []u8, want: int): int {
    var got := 0
    for got < want {
        k := s.Read(io, mut out[got..want]) else {
            return got
        }
        if k == 0 {
            return got
        }
        got += k
    }
    return got
}

// MixedServer accepts one TCP connection, echoes 8 bytes, and logs step.
MixedServer(l: &net.Listener, io: Io, m: &Mutex[HeapList[u8]], h: &Heap) {
    conn := l.Accept(io) else {
        return
    }
    defer conn.Close()
    var buf: [8]u8 = [0; 8]
    n := ReadExact(&conn, io, mut buf, 8)
    if n != 8 {
        return
    }
    conn.WriteAll(io, buf[0..n]) else {
        return
    }
    var g := m.Lock(io.NoCancel()) else {
        return
    }
    g.Mut().Push(h.Alloc(), TagServer) else {}
    g.Unlock()
}

// MixedClient dials addr, sends 8 bytes, reads all 8 echoed bytes, and logs step.
MixedClient(io: Io, addr: str, out: &Mutex[HeapList[u8]], h: &Heap) {
    c := net.Dial(io, addr) else {
        return
    }
    defer c.Close()
    c.WriteAll(io, "ping-tcp".AsBytes()) else {
        return
    }
    var buf: [8]u8 = [0; 8]
    n := ReadExact(&c, io, mut buf, 8)
    var g := out.Lock(io.NoCancel()) else {
        return
    }
    g.Mut().Push(h.Alloc(), TagClient) else {}
    g.Mut().Extend(h.Alloc(), buf[0..n]) else {}
    g.Unlock()
}

// MixedFileTimer sleeps, reads a file, and logs its bytes.
MixedFileTimer(io: Io, out: &Mutex[HeapList[u8]], h: &Heap) {
    io.Sleep(time.Millis(2)) else {
        return
    }
    var a := Arena.New(h) else {
        return
    }
    defer a.Free()
    data := fs.ReadBytes(&a, io, "cfg.txt") else {
        return
    }
    var g := out.Lock(io.NoCancel()) else {
        return
    }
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
    io.Sleep(time.Millis(ms)) else {
        return
    }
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
    io.Sleep(time.Millis(999)) else {
        return
    }
}

// DivergedDeadlock blocks on ch waiting for another task that is parked at the barrier.
DivergedDeadlock(io: Io, ch: &Chan[int]) {
    _ = ch.Recv(io) else {
        return
    }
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
            sys.io.Sleep(time.Millis(10)) else {
                break
            }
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
