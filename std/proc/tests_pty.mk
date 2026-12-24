// Why: a pseudo-terminal fails at its edges: a deadline mid-call, output left
// after its child's exit, sizes a target refuses, a Spawn during a Read.
// What: edge-case test blocks of proc.Pty, with the readers SpPtyToEnd and
// SpPtyCutToEnd, and SpRunBlocked, the guard of a "(blocked ...)" block.
// How: a child is this test executable run again with SpChild's modes
// (tests_spawn.mk); run by std/std-proc_spawnblocks_test.go and TestStdIo_TestBlocks.

import std.core
import std.raw
import std.time

// Regression blocks, each named after the behaviour it pins. A block
// whose fix needs a runtime change not yet made runs its assertion
// only when MK_PROC3_BLOCKED is set
// (SpRunBlocked), so it can be shown to fail today and turned on with one
// line when the fix lands. The blocks whose names end "(blocked ...)" are
// guarded so.

// SpRunBlocked: MK_PROC3_BLOCKED is set and not empty.
SpRunBlocked(sys: &System): bool {
    v := sys.Env("MK_PROC3_BLOCKED") else return false
    return v.Len() > 0
}

test "Pty.WriteAll to a child that never reads ends by its deadline, Canceled, and the Pty still closes (prefix)" (sys: &System) {
    if sys.args.Len() > 2 {
        SpChild(sys)
    }
    io := sys.io
    p := Pty.Open(io, 80, 24).Must()
    var a: [3]str = [sys.args[0], sys.args[1], "sleep"]
    var c := DefaultCommand
    c.args = &a
    c.terminal = some(&p)
    (child, stdin, stdout, stderr) := Spawn(sys.arena, io, &c).Must()
    SpCloseEnds(stdin, stdout, stderr)
    n := 4_000_000
    data := sys.arena.Slice[u8](n).Must()
    for i in 0..n {
        data[i] = if i % 64 == 63 { 13 } else { 97 }
    }
    var failed := false
    scope s := io.Scope() {
        s.CancelAfter(time.Millis(300))
        p.WriteAll(io, data[..]) else e {
            failed = PtSame(PtName(e), "Canceled") && s.Expired()
        }
    }
    child.Kill().Must()
    // The echo of what was written is left on p (SpWaitReading).
    _ = SpWaitReading(io, &p, child)
    p.Close()
    Assert(failed)
}

// SpPtyToEnd reads p under a deadline of ms until 0 or the deadline:
// (the bytes read, whether 0 came).
SpPtyToEnd(io: Io, p: &Pty, buf: mut []u8, ms: i64): (total: int, end: bool) {
    var total := 0
    var end := false
    scope s := io.Scope() {
        s.CancelAfter(time.Millis(ms))
        for !end {
            k := p.Read(io, buf) else e {
                Assert(PtSame(PtName(e), "Canceled") && s.Expired())
                return (total, end: false)
            }
            end = k == 0
            total += k
        }
    }
    return (total, end)
}

test "Pty.Read after its only child was waited for returns its output, then the end (0), on both targets" (sys: &System) {
    if sys.args.Len() > 2 {
        SpChild(sys)
    }
    // Not macOS: there the last close of a pty's peer, at the child's exit,
    // waits at most 60 ticks for the master to read and then discards the
    // output left (XNU's ptsclose and ttyclose), so a read after the wait
    // finds only the end.
    if Target.os == core.Os.Macos {
        return
    }
    io := sys.io
    p := Pty.Open(io, 80, 24).Must()
    var a: [6]str = [sys.args[0], sys.args[1], "gen", "5", "0", "0"]
    var c := DefaultCommand
    c.args = &a
    c.terminal = some(&p)
    (child, stdin, stdout, stderr) := Spawn(sys.arena, io, &c).Must()
    SpCloseEnds(stdin, stdout, stderr)
    Assert(SpCode(child.Wait(io).Must()) == 0)
    var b: [8192]u8 = [0; 8192]
    (total, end) := SpPtyToEnd(io, &p, mut b, 10000)
    p.Close()
    // On Windows the end comes once the console's last child has been
    // waited for, as Linux's EIO does.
    Assert(end && total >= 5)
}

test "Pty.Open and Resize refuse a size the runtime would answer Other for as Os(0), never OutOfMemory, and Pipe and Pty.Open still open" (sys: &System) {
    io := sys.io
    // The runtime's size check answers Other with no code, which
    // SpawnCheck reads as memory: SizeOk must refuse first, on both
    // targets, including sizes Linux's sys accepts (to 65,535).
    var bad: [5][2]int = [[0, 24], [80, 0], [32_768, 24], [80, 65_535], [65_536, 65_536]]
    for s in bad {
        e := Pty.Open(io, s[0], s[1]) else f {
            Assert(SpIsOs(f, 0))
            continue
        }
        e.Close()
        Assert(false)
    }
    p := Pty.Open(io, 80, 24).Must()
    for s in bad {
        p.Resize(io, s[0], s[1]) else f {
            Assert(SpIsOs(f, 0))
            continue
        }
        Assert(false)
    }
    p.Close()
    (r, w) := Pipe(io).Must()
    r.Close()
    w.Close()
}

// SpPtyCutToEnd reads p to its end with each Read under a deadline of 0
// to 6 ms, round after round (at most 4,000): the bytes read.
SpPtyCutToEnd(io: Io, p: &Pty, buf: mut []u8): int {
    var total := 0
    for round in 0..4000 {
        var k := -1
        scope d := io.Scope() {
            d.CancelAfter(time.Millis(i64(round % 7)))
            k = p.Read(io, buf) else e {
                Assert(PtSame(PtName(e), "Canceled"))
                -1
            }
        }
        if k == 0 {
            return total
        }
        if k > 0 {
            total += k
        }
    }
    Panic("Pty.Read gave no end in 4,000 rounds")
}

// SpPtyPass reads p to its end: plainly in pass 0, cut by deadlines
// (SpPtyCutToEnd) in pass 1; the bytes read.
SpPtyPass(io: Io, p: &Pty, pass: int): int {
    var b: [256]u8 = [0; 256]
    if pass == 0 {
        (total, end) := SpPtyToEnd(io, p, mut b, 10000)
        Assert(end)
        return total
    }
    return SpPtyCutToEnd(io, p, mut b)
}

test "Pty.Read cut by deadlines of 0 to 6 ms, round after round, loses no byte: the end comes, and on Linux the same child's output has the same length read with and without cuts (repeatable)" (sys: &System) {
    if sys.args.Len() > 2 {
        SpChild(sys)
    }
    io := sys.io
    var a: [6]str = [sys.args[0], sys.args[1], "gen", "300", "0", "0"]
    var totals: [2]int = [0, 0]
    for pass in 0..2 {
        p := Pty.Open(io, 80, 24).Must()
        var c := DefaultCommand
        c.args = &a
        c.terminal = some(&p)
        (child, stdin, stdout, stderr) := Spawn(sys.arena, io, &c).Must()
        SpCloseEnds(stdin, stdout, stderr)
        // macOS reads before the wait: there the last close of a pty's
        // peer, at the child's exit, waits at most 60 ticks for the master
        // to read and then discards the output left (XNU's ptsclose).
        if Target.os == core.Os.Macos {
            totals[pass] = SpPtyPass(io, &p, pass)
            Assert(SpCode(child.Wait(io).Must()) == 0)
        } else {
            Assert(SpCode(child.Wait(io).Must()) == 0)
            totals[pass] = SpPtyPass(io, &p, pass)
        }
        p.Close()
    }
    Assert(totals[0] >= 300 && totals[1] >= 300)
    if !SpWin() {
        Assert(totals[0] == totals[1])
    }
}

// SpX1Read reads p under 20 ms deadlines until stop is set; an answer
// other than bytes, a cut or the end adds 1 to errs, and a marker byte
// (254, which only SpX1Churn's pipes carry) among the bytes 1 to bad.
SpX1Read(io: Io, p: &Pty, stop: &raw.Atomic[u32], errs: &raw.Atomic[u32], bad: &raw.Atomic[u32]) {
    var b: [4096]u8 = [0; 4096]
    for stop.Load() == 0 {
        n := SpX1ReadOnce(io, p, mut b)
        if n < 0 {
            _ = errs.Add(1)
        }
        m := if n > 0 { n } else { 0 }
        for i in 0..m {
            if b[i] == 254 {
                _ = bad.Add(1)
            }
        }
        if n == 0 {
            io.Sleep(time.Millis(1)) else {}
        }
    }
}

// SpX1ReadOnce is one Pty.Read under a 20 ms deadline: the bytes, 0 for a
// cut or the end, -1 for any other answer.
SpX1ReadOnce(io: Io, p: &Pty, b: mut []u8): int {
    scope s := io.Scope() {
        s.CancelAfter(time.Millis(20))
        n := p.Read(io, b) else e return if PtSame(PtName(e), "Canceled") { 0 } else { -1 }
        return n
    }
}

// SpX1Write writes "x" to p under 20 ms deadlines until stop is set; an
// invalid handle (Os(6)) adds 1 to bad (a closed console's input pipe may
// refuse a write, which is no fault).
SpX1Write(io: Io, p: &Pty, stop: &raw.Atomic[u32], bad: &raw.Atomic[u32]) {
    for stop.Load() == 0 {
        scope s := io.Scope() {
            s.CancelAfter(time.Millis(20))
            p.WriteAll(io, "x".AsBytes()) else e {
                if SpIsOs(e, 6) {
                    _ = bad.Add(1)
                }
            }
        }
        io.Sleep(time.Millis(1)) else {}
    }
}

// SpX1Churn makes, fills with markers and closes pipes until stop is set:
// another byte in one (the Pty's "x") adds 1 to bad.
SpX1Churn(io: Io, stop: &raw.Atomic[u32], bad: &raw.Atomic[u32]) {
    var mark: [64]u8 = [254; 64]
    var b: [256]u8 = [0; 256]
    for stop.Load() == 0 {
        (r, w) := Pipe(io).Must()
        w.WriteAll(io, &mark) else {}
        w.Close()
        var k := 0
        SpDrain(io, &r, mut b, mut k)
        r.Close()
        for i in 0..k {
            if b[i] != 254 {
                _ = bad.Add(1)
            }
        }
        if k != 64 {
            _ = bad.Add(1)
        }
    }
}

test "a Pty read and written by two tasks while a third Spawns on it, each child waited for so Windows reopens the console, never reaches a closed or reused handle (blocked on rt's ConsoleSwap)" (sys: &System) {
    if sys.args.Len() > 2 {
        SpChild(sys)
    }
    // Windows only: Linux's Pty keeps its one handle. Runs with
    // MK_PROC3_BLOCKED until rt stops closing the handles under a Read or
    // WriteAll.
    if !SpWin() || !SpRunBlocked(sys) {
        return
    }
    io := sys.io
    p := Pty.Open(io, 80, 24).Must()
    var a: [6]str = [sys.args[0], sys.args[1], "gen", "0", "0", "0"]
    stop := raw.Atomic[u32].New(0)
    // One counter per symptom, so the failing Assert names it.
    rerr := raw.Atomic[u32].New(0)
    rmark := raw.Atomic[u32].New(0)
    wbad := raw.Atomic[u32].New(0)
    churn := raw.Atomic[u32].New(0)
    spawns := raw.Atomic[u32].New(0)
    scope g := io.Scope() {
        // Four readers, not one: with
        // one the block failed 2 runs in 3, with four a probe
        // saw over 100 read errors in every run.
        for _ in 0..4 {
            g.go SpX1Read(io, &p, &stop, &rerr, &rmark)
        }
        g.go SpX1Write(io, &p, &stop, &wbad)
        g.go SpX1Churn(io, &stop, &churn)
        g.go SpX1Churn(io, &stop, &churn)
        for _ in 0..300 {
            var c := DefaultCommand
            c.args = &a
            c.terminal = some(&p)
            (child, stdin, stdout, stderr) := Spawn(sys.arena, io, &c) else {
                _ = spawns.Add(1)
                continue
            }
            SpCloseEnds(stdin, stdout, stderr)
            _ = child.Wait(io).Must()
        }
        stop.Store(1)
    }
    p.Close()
    Assert(spawns.Load() == 0)
    Assert(rmark.Load() == 0)
    Assert(churn.Load() == 0)
    Assert(wbad.Load() == 0)
    Assert(rerr.Load() == 0)
}
