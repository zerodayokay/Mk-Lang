// Why: recovery tests need the same access checks after every restart,
// and sparse workloads must keep a bounded amount of per-page bookkeeping.
// What: simulated write-only files, root and subtree rename, repeated
// truncation and sparse tail tests.
// How: public fs operations check namespace and handle effects. A private
// Node exposes page and dirty vector sizes without timing assertions.

import std.fs

test "Sim recovery refuses reads on write-only files without consuming a byte" (sys: &System) {
    var sim := Sim.New(sys.arena, 71).Must()
    defer sim.Free()
    io := sim.Io()
    fs.WriteAtomic(sys.arena, io, "checkpoint", "v1".AsBytes()).Must()
    for append in [false, true] {
        var opts := fs.Append
        opts.append = append
        var f := fs.OpenWith(io, "checkpoint", opts).Must()
        var b: [2]u8 = [0xEF; 2]
        var denied := 0
        _ = f.Read(io, mut b) else e {
            match e {
                fs.Denied { denied += 1 }
                _ {}
            }
        }
        _ = f.ReadAt(io, 0, mut b) else e {
            match e {
                fs.Denied { denied += 1 }
                _ {}
            }
        }
        f.WriteAll(io, "V".AsBytes()).Must()
        f.Close(io).Must()
        Assert(denied == 2 && b[0] == 0xEF && b[1] == 0xEF)
    }
    Assert(fs.ReadText(sys.arena, io, "checkpoint").Must() == "V1V")
}

test "Sim recovery excludes implicit roots as rename destinations" (sys: &System) {
    var sim := Sim.New(sys.arena, 72).Must()
    defer sim.Free()
    io := sim.Io()
    fs.WriteAtomic(sys.arena, io, "log", "a".AsBytes()).Must()
    fs.MakeDir(io, "snap").Must()
    for target in [".", "/", "/dir/..", "dir/.."] {
        for src in ["log", "snap"] {
            var rejected := false
            fs.Rename(io, src, target) else {
                rejected = true
            }
            Assert(rejected)
        }
    }
    next := sim.Restart()
    Assert(fs.ReadText(sys.arena, next, "log").Must() == "a")
    d := fs.Dir.Open(next, "snap").Must()
    d.Close()
}

test "Sim recovery rejects a subtree rename that would lose access to a descendant" (sys: &System) {
    var sim := Sim.New(sys.arena, 73).Must()
    defer sim.Free()
    io := sim.Io()
    fs.MakeDir(io, "a").Must()
    fs.WriteAtomic(sys.arena, io, "a/x", "durable".AsBytes()).Must()
    name: [4096]u8 = [b'd'; 4096]
    path := str.From(&name).Must()
    var rejected := false
    fs.Rename(io, "a", path) else e {
        match e {
            fs.InvalidPath { rejected = true }
            _ {}
        }
    }
    Assert(rejected)
    Assert(fs.ReadText(sys.arena, io, "a/x").Must() == "durable")
    dst := str.From(name[..4094]).Must()
    fs.Rename(io, "a", dst).Must()
    child := sys.arena.Fmt("{dst}/x", (dst)).Must()
    Assert(fs.ReadText(sys.arena, sim.Restart(), child).Must() == "durable")
}

RecoveryNode(): Node {
    return Node(
        path: Vec[u8].Empty(),
        kind: NFile,
        linked: true,
        pages: Vec[PageEnt].Empty(),
        dirty: Vec[i64].Empty(),
        ..zero
    )
}

test "Sim recovery truncating a sparse hole preserves the hole" {
    var n := RecoveryNode()
    defer FreeNode(mut n)
    Assert(TruncNode(mut n, MaxFileSize))
    Assert(TruncNode(mut n, MaxFileSize - 1))
    Assert(n.pages.Len() == 0 && n.dirty.Len() == 0)
}

test "Sim recovery repeated grow and shrink bounds dirty state and restores synced bytes" {
    var n := RecoveryNode()
    defer FreeNode(mut n)
    Assert(WriteNode(mut n, 8192, "A".AsBytes()) == 1)
    Assert(SyncNode(mut n))
    for _ in 0..1024 {
        Assert(WriteNode(mut n, 8192, "B".AsBytes()) == 1)
        Assert(TruncNode(mut n, 4096))
    }
    Assert(n.pages.Len() == 1 && n.dirty.Len() <= 1)
    RevertNode(mut n)
    var b: [1]u8 = [0]
    Assert(ReadNode(&n, 8192, mut b) == 1 && b[0] == b'A')
}
