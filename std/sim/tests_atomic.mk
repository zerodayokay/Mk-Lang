// Why: A replacement must appear whole, including at each failure point.
//
// What: Simulated tests of fs.WriteAtomic and fs.StageAtomic.
//
// How: Use a Sim's disk, preserving its slot and run token when replacing
// individual Io entries for faults that Sim.FailNext does not name.

import std.core
import std.fs
import std.mem
import std.raw

// With a known random stream a destination can have the first temporary
// name. It must still be absent when the rename starts.
AtomicZeros(io: Io, b: mut []u8): core.IoResult {
    for i in 0..b.Len() {
        b[i] = 0
    }
    return Ok(0)
}

AtomicCheckName(io: Io, src: str, dst: str): core.IoResult {
    _ = fs.Stat(io, dst) else e {
        match e {
            fs.NotFound { return SimRename(io, src, dst) }
            _ { Assert(false) }
        }
    }
    return Fail(core.SysErr.Exists)
}

AtomicNameTable(): core.IoTable {
    var t := SimTable
    t.random = AtomicZeros
    t.rename = AtomicCheckName
    return t
}

const AtomicName = AtomicNameTable()

test "StageAtomic and WriteAtomic keep a destination resembling a temporary name private until rename" (sys: &System) {
    var sim := try Sim.New(sys.arena, 99)
    defer sim.Free()
    io := core.MakeIo(raw.Of(&AtomicName), core.IoFlags(sim.Io()))
    path := ".tmp-0000000000000000"
    try fs.WriteAtomic(sys.arena, io, path, b"whole")
    Assert(try fs.ReadText(sys.arena, io, path) == "whole")
}

AtomicNoClose(io: Io, h: uint): core.IoResult {
    return Fail(core.SysErr.Denied)
}

AtomicNoRename(io: Io, src: str, dst: str): core.IoResult {
    return Fail(core.SysErr.Denied)
}

AtomicNoSyncDir(io: Io, a: *core.IoCallArgs): core.IoResult {
    unsafe "Io.call's argument is live until the entry returns" {
        if (*a).op == core.IoOpDirSync {
            return Fail(core.SysErr.Denied)
        }
    }
    return SimCall(io, a)
}

AtomicShort(io: Io, h: uint, data: []u8, pos: i64): core.IoResult {
    n := if data.Len() > 2 { 2 } else { data.Len() }
    return SimWrite(io, h, data[..n], pos)
}

AtomicPartial(io: Io, h: uint, data: []u8, pos: i64): core.IoResult {
    if pos > 0 {
        return Fail(core.SysErr.NoSpace)
    }
    return AtomicShort(io, h, data, pos)
}

AtomicZero(io: Io, h: uint, data: []u8, pos: i64): core.IoResult {
    return Ok(0)
}

// These tables change exactly one entry. In particular, a failed close
// leaves a real Sim handle for Abandon to release.
AtomicFaultTable(kind: int): core.IoTable {
    var t := SimTable
    match kind {
        0 { t.close = AtomicNoClose }
        1 { t.rename = AtomicNoRename }
        2 { t.call = AtomicNoSyncDir }
        3 { t.write = AtomicShort }
        4 { t.write = AtomicPartial }
        _ { t.write = AtomicZero }
    }
    return t
}

const AtomicCloseFault = AtomicFaultTable(0)
const AtomicRenameFault = AtomicFaultTable(1)
const AtomicDirFault = AtomicFaultTable(2)
const AtomicShortWrites = AtomicFaultTable(3)
const AtomicPartialFault = AtomicFaultTable(4)
const AtomicZeroFault = AtomicFaultTable(5)

// Both the namespace and the handle table matter. An open file can
// survive a successful unlink.
AtomicClean(a: &Arena, io: Io, want: str) {
    Assert(fs.ReadText(a, io, "/cfg/name").Must() == want)
    var d := fs.Dir.Open(io, "/cfg").Must()
    Assert(d.Next(a, io).Must().Must().name.Str().Must() == "name")
    Assert(d.Next(a, io).Must().IsNone())
    d.Close()
    e := Enter(io)
    Assert(e.ok)
    w := WorldOf(&e)
    var open := 0
    for i in 0..w.handles.Len() {
        if w.handles.Get(i).kind != 0 {
            open += 1
        }
    }
    Leave(&e)
    Assert(open == 0)
}

AtomicPublished(r: fs.CommitResult) {
    match r {
        .Published {}
        _ { Assert(false) }
    }
}

test "StageAtomic distinguishes write, sync, close and rename failure from a published file with unconfirmed durability" (sys: &System) {
    var s := try Sim.New(sys.arena, 101)
    defer s.Free()
    try fs.MakeDir(s.Io(), "/cfg")
    for failure in ["write", "sync", "close", "rename", "directory"] {
        io := s.Io()
        try fs.WriteAtomic(sys.arena, io, "/cfg/name", b"old")
        flags := core.IoFlags(io)
        injected := match failure {
            "close" { core.MakeIo(raw.Of(&AtomicCloseFault), flags) }
            "rename" { core.MakeIo(raw.Of(&AtomicRenameFault), flags) }
            "directory" { core.MakeIo(raw.Of(&AtomicDirFault), flags) }
            _ { io }
        }
        var buf: [8]u8 = [0; 8]
        var stage := try fs.StageAtomic(sys.arena, injected, "/cfg/name", mut buf)
        onerr stage.Abandon()
        var w := stage.Writer()
        try w.Str("new")
        if failure == "write" {
            s.FailNext(Op.Write, Fault.NoSpace)
        }
        if failure == "sync" {
            s.FailNext(Op.Sync, Fault.NoSpace)
        }
        match stage.Commit() {
            .Failed(cause) {
                match cause {
                    fs.NoSpace { Assert(failure == "write" || failure == "sync") }
                    fs.Denied { Assert(failure == "close" || failure == "rename") }
                    _ { Assert(false) }
                }
            }
            .Unconfirmed(cause) {
                Assert(failure == "directory")
                match cause {
                    fs.Denied {}
                    _ { Assert(false) }
                }
                try fs.SyncDir(io, "/cfg")
            }
            .Published { Assert(false) }
        }
        want := if failure == "directory" { "new" } else { "old" }
        AtomicClean(sys.arena, io, want)
        after := s.Restart()
        AtomicClean(sys.arena, after, want)
        // A new stage retries a pre-publication failure from the beginning.
        if failure != "directory" {
            var next := try fs.StageAtomic(sys.arena, after, "/cfg/name", mut buf)
            onerr next.Abandon()
            var w2 := next.Writer()
            try w2.Str("retry")
            AtomicPublished(next.Commit())
            AtomicClean(sys.arena, after, "retry")
        }
    }
    // The whole-buffer convenience function still ignores a directory
    // sync failure and reports the replacement as successful.
    wrap := core.MakeIo(raw.Of(&AtomicDirFault), core.IoFlags(s.Io()))
    try fs.WriteAtomic(sys.arena, wrap, "/cfg/name", b"whole")
    AtomicClean(sys.arena, s.Restart(), "whole")
}

test "StageAtomic writes every split through short writes and an empty or small buffer" (sys: &System) {
    var s := try Sim.New(sys.arena, 87)
    defer s.Free()
    try fs.MakeDir(s.Io(), "/cfg")
    data := "abcdefghijklmnopqrstuvwxyz"
    var buf: [32]u8 = [0; 32]
    for cap in [0, 1, 4, 8, 26, 32] {
        for split in 0..data.Len() + 1 {
            io := core.MakeIo(raw.Of(&AtomicShortWrites), core.IoFlags(s.Io()))
            var stage := try fs.StageAtomic(sys.arena, io, "/cfg/name", mut buf[..cap])
            onerr stage.Abandon()
            var first := stage.Writer()
            try first.Str(data[..split])
            var second := stage.Writer()
            try second.Str("")
            try second.Str(data[split..])
            AtomicPublished(stage.Commit())
            AtomicClean(sys.arena, s.Io(), data)
        }
    }
    AtomicClean(sys.arena, s.Restart(), data)
}

test "StageAtomic keeps a partial or zero write failure across Writer loans and refuses to publish" (sys: &System) {
    var s := try Sim.New(sys.arena, 89)
    defer s.Free()
    io := s.Io()
    try fs.MakeDir(io, "/cfg")
    try fs.WriteAtomic(sys.arena, io, "/cfg/name", b"old")
    flags := core.IoFlags(io)
    for partial in [false, true] {
        faulty := if partial {
            core.MakeIo(raw.Of(&AtomicPartialFault), flags)
        } else {
            core.MakeIo(raw.Of(&AtomicZeroFault), flags)
        }
        for cap in [0, 8] {
            var buf: [8]u8 = [0; 8]
            var stage := try fs.StageAtomic(sys.arena, faulty, "/cfg/name", mut buf[..cap])
            var w := stage.Writer()
            var failed := 0
            w.Str("broken") else {
                failed += 1
            }
            Assert(failed == if cap == 0 { 1 } else { 0 })
            w.Flush() else {
                failed += 1
            }
            var again := stage.Writer()
            again.Str("x") else {
                failed += 1
            }
            again.Flush() else {
                failed += 1
            }
            Assert(failed == if cap == 0 { 4 } else { 3 })
            match stage.Commit() {
                .Failed(cause) {
                    match cause {
                        fs.NoSpace { Assert(partial) }
                        fs.Os(code) { Assert(!partial && code == 0) }
                        _ { Assert(false) }
                    }
                }
                _ { Assert(false) }
            }
            AtomicClean(sys.arena, io, "old")
        }
    }
}

AtomicCanceled(result: fs.CommitResult, published: bool) {
    cause := match result {
        .Failed(cause) {
            Assert(!published)
            cause
        }
        .Unconfirmed(cause) {
            Assert(published)
            cause
        }
        .Published {
            Assert(false)
            return
        }
    }
    match cause {
        Canceled {}
        _ { Assert(false) }
    }
}

AtomicOpenCanceled(a: &Arena, io: Io, buf: mut []u8): bool {
    stage := fs.StageAtomic(a, io, "/cfg/name", buf) else e {
        return match e {
            Canceled { true }
            _ { false }
        }
    }
    stage.Abandon()
    return false
}

test "StageAtomic handles cancellation during staging, writing and commit and cleans up under a canceled scope" (sys: &System) {
    var s := try Sim.New(sys.arena, 83)
    defer s.Free()
    io := s.Io()
    try fs.MakeDir(io, "/cfg")
    try fs.WriteAtomic(sys.arena, io, "/cfg/name", b"old")
    var buf: [8]u8 = [0; 8]
    scope sc := io.Scope() {
        sc.Cancel()
        Assert(AtomicOpenCanceled(sys.arena, io, mut buf))
    }
    AtomicClean(sys.arena, io, "old")
    for step in ["buffered", "flush", "sync", "abandon"] {
        var stage := try fs.StageAtomic(sys.arena, io, "/cfg/name", mut buf)
        var w := stage.Writer()
        w.Str("new").Must()
        if step == "sync" {
            w.Flush().Must()
        }
        scope sc := io.Scope() {
            sc.Cancel()
            if step == "flush" {
                var failed := false
                w.Flush() else {
                    failed = true
                }
                Assert(failed)
            }
            if step == "abandon" {
                stage.Abandon()
            } else {
                AtomicCanceled(stage.Commit(), false)
            }
        }
        AtomicClean(sys.arena, io, "old")
    }
}

test "StageAtomic keeps the old file until rename and the new one after it at every crash point" (sys: &System) {
    var s := try Sim.New(sys.arena, 25)
    defer s.Free()
    try fs.MakeDir(s.Io(), "/cfg")
    for cut in 0..6 {
        io := s.Io()
        try fs.WriteAtomic(sys.arena, io, "/cfg/name", b"old")
        var buf: [8]u8 = [0; 8]
        var stage := try fs.StageAtomic(sys.arena, io, "/cfg/name", mut buf)
        var w := stage.Writer()
        w.Str("new").Must()
        // The next five counted calls are the final write, data sync,
        // close, rename and directory sync. A crash prevents cleanup.
        e := Enter(io)
        Assert(e.ok)
        world := WorldOf(&e)
        world.crash = i64(cut)
        Leave(&e)
        result := stage.Commit()
        if cut == 5 {
            AtomicPublished(result)
        } else {
            AtomicCanceled(result, cut == 4)
        }
        want := if cut >= 4 { "new" } else { "old" }
        Assert(try fs.ReadText(sys.arena, s.Restart(), "/cfg/name") == want)
    }
}

test "StageAtomic streams into a unique file in the simulated parent and accepts a second independent stage" (sys: &System) {
    var s := try Sim.New(sys.arena, 29)
    defer s.Free()
    io := s.Io()
    try fs.MakeDir(io, "/cfg")
    try fs.WriteAtomic(sys.arena, io, "/cfg/name", b"old")
    var a: [3]u8 = [0; 3]
    var b: [0]u8 = []
    var stage := try fs.StageAtomic(sys.arena, io, "/cfg\\name", mut a)
    onerr stage.Abandon()
    var rival := try fs.StageAtomic(sys.arena, io, "/cfg/name", mut b)
    onerr rival.Abandon()
    var first := stage.Writer()
    try first.Str("prefix")
    try first.Str("end")
    var second := rival.Writer()
    try second.Str("other")
    Assert(try fs.ReadText(sys.arena, io, "/cfg/name") == "old")
    var d := try fs.Dir.Open(io, "/cfg")
    var staged := 0
    var total: i64 = 0
    for ent := d.Next(sys.arena, io).Must() {
        if ent.name.Str().Must() != "name" {
            staged += 1
            total += ent.size
        }
    }
    d.Close()
    Assert(staged == 2 && total == 11)
    rival.Abandon()
    AtomicPublished(stage.Commit())
    AtomicClean(sys.arena, s.Restart(), "prefixend")
}

// A redundant run of separators makes the temporary name large enough
// to need a second arena chunk. The simulated disk cleans it to /cfg/name.
AtomicAllocate(a: &Alloc, io: Io, path: str): fs.Error|OutOfMemory!void {
    var scratch := try Arena.NewIn(a)
    defer scratch.Free()
    var buf: [8]u8 = [0; 8]
    stage := try fs.StageAtomic(&scratch, io, path, mut buf)
    stage.Abandon()
}

test "StageAtomic handles one-shot and persistent refusal of every allocation before opening" (sys: &System) {
    var s := try Sim.New(sys.arena, 61)
    defer s.Free()
    io := s.Io()
    try fs.MakeDir(io, "/cfg")
    try fs.WriteAtomic(sys.arena, io, "/cfg/name", b"old")
    pad: [5000]u8 = [b'/'; 5000]
    path := try sys.arena.Fmt("{pad}cfg/name", (pad: str.From(pad[..]).Must()))
    c := mem.Counting.New(sys.heap.Alloc())
    probe := mem.Failing.New(c.Alloc(), -1)
    try AtomicAllocate(probe.Alloc(), io, path)
    Assert(probe.Requests() >= 2)
    for at in 0..probe.Requests() {
        for persistent in [false, true] {
            f := if persistent {
                mem.Failing.NewFrom(c.Alloc(), at)
            } else {
                mem.Failing.New(c.Alloc(), at)
            }
            var refused := false
            AtomicAllocate(f.Alloc(), io, path) else e {
                match e {
                    OutOfMemory { refused = true }
                    _ { Assert(false) }
                }
            }
            Assert(refused && f.Failed() == 1 && c.Bytes() == 0 && c.Live() == 0)
            AtomicClean(sys.arena, io, "old")
            if !persistent {
                try AtomicAllocate(f.Alloc(), io, path)
            } else {
                try AtomicAllocate(c.Alloc(), io, path)
            }
            Assert(c.Bytes() == 0 && c.Live() == 0)
            AtomicClean(sys.arena, io, "old")
        }
    }
}
