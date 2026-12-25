// Why: under a simulated Io a create, rename or remove is durable at once,
// so fs.SyncDir must succeed on a directory without changing the run, and
// still answer a file and a missing path as the native call does.
// What: a test block for fs.SyncDir under a Sim.
// How: the block makes a directory and a file in a Sim, syncs, restarts the
// machine and checks the names survived, then asks for a file and a
// missing path.

import std.fs

test "under std.sim fs.SyncDir succeeds on a directory, keeps the names a restart keeps, and is NotDirectory on a file and NotFound on nothing" (sys: &System) {
    var s := Sim.New(sys.arena, 7).Must()
    io := s.Io()
    fs.MakeDir(io, "d").Must()
    var f := fs.Create(io, "d/f").Must()
    f.WriteAll(io, "x".AsBytes()).Must()
    f.Sync(io).Must()
    f.Close(io).Must()
    fs.SyncDir(io, "d").Must()
    fs.SyncDir(io, "/").Must()
    io2 := s.Restart()
    fs.SyncDir(io2, "d").Must()
    Assert(fs.ReadText(sys.arena, io2, "d/f").Must() == "x")
    var file_err := ""
    fs.SyncDir(io2, "d/f") else e {
        file_err = sys.arena.Fmt("{e}").Must()
    }
    var gone_err := ""
    fs.SyncDir(io2, "nope") else e {
        gone_err = sys.arena.Fmt("{e}").Must()
    }
    s.Free()
    Assert(file_err == "NotDirectory")
    Assert(gone_err == "NotFound")
}
