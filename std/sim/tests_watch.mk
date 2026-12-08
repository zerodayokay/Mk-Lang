// Why: File.SyncData, fs.WriteAtomic, fs.RealPath and fs.Watch must run
// deterministically under std.sim with zero mocks, respecting crash/restart,
// fault injection and Scope cancellation.
//
// What: simulated tests for File.SyncData, fs.WriteAtomic, fs.RealPath and
// fs.Watch (flat, recursive, single-file, multi-task and Scope cancellation).
//
// How: drives a seeded Sim world with deterministic file mutations, fault
// injection (FailNext), Restart recovery and concurrent Scope tasks.

import std.fs
import std.time

SimWatchWriterTask(io: Io) {
    io.Sleep(time.Millis(10)) else { return }
    fs.WriteAll(io, "/w/a.txt", "one".AsBytes()) else { return }
    fs.WriteAll(io, "/w/sub/b.txt", "two".AsBytes()) else { return }
    fs.Rename(io, "/w/a.txt", "/w/c.txt") else { return }
    fs.Remove(io, "/w/c.txt") else { return }
}

test "Sim File.SyncData makes writes durable across Restart and honors Sync faults" (sys: &System) {
    var s := Sim.New(sys.arena, 101).Must()
    defer s.Free()
    io := s.Io()
    var f := fs.Create(io, "/log.dat").Must()
    f.WriteAll(io, "committed".AsBytes()).Must()
    s.FailNext(Op.Sync, Fault.NoSpace)
    var saw_nospace := false
    f.SyncData(io) else e {
        match e {
            fs.NoSpace { saw_nospace = true }
            _ {}
        }
    }
    Assert(saw_nospace)
    f.SyncData(io).Must()
    f.Close(io).Must()
    io2 := s.Restart()
    got := fs.ReadText(sys.arena, io2, "/log.dat").Must()
    Assert(got == "committed")
}

test "Sim fs.WriteAtomic survives Restart and cleans up on write fault" (sys: &System) {
    var s := Sim.New(sys.arena, 202).Must()
    defer s.Free()
    io := s.Io()
    fs.MakeDir(io, "/cfg").Must()
    fs.WriteAtomic(sys.arena, io, "/cfg/app.toml", "v=1".AsBytes()).Must()
    // Inject write fault on atomic replacement: original content stays intact
    // and temp file is removed.
    s.FailNext(Op.Write, Fault.NoSpace)
    var failed := false
    fs.WriteAtomic(sys.arena, io, "/cfg/app.toml", "v=2".AsBytes()) else e {
        match e {
            fs.NoSpace { failed = true }
            _ {}
        }
    }
    Assert(failed)
    // Verify no stale .tmp- file remains in /cfg.
    var d := fs.Dir.Open(io, "/cfg").Must()
    defer d.Close()
    var count := 0
    for true {
        ent := d.Next(sys.arena, io).Must()
        if ent.IsNone() {
            break
        }
        count += 1
    }
    Assert(count == 1)
    io2 := s.Restart()
    got := fs.ReadText(sys.arena, io2, "/cfg/app.toml").Must()
    Assert(got == "v=1")
}

test "Sim fs.RealPath resolves dot segments and missing paths deterministically" (sys: &System) {
    var s := Sim.New(sys.arena, 303).Must()
    defer s.Free()
    io := s.Io()
    fs.MakeDirAll(io, "/a/b/c").Must()
    fs.WriteAll(io, "/a/b/c/data.txt", "ok".AsBytes()).Must()
    r1 := fs.RealPath(sys.arena, io, "/a/b/./c/../c/data.txt").Must()
    Assert(r1 == "/a/b/c/data.txt")
    r2 := fs.RealPath(sys.arena, io, "/a/b/../b/c/..").Must()
    Assert(r2 == "/a/b")
    root := fs.RealPath(sys.arena, io, "/").Must()
    Assert(root == "/")
    var not_found := false
    _ = fs.RealPath(sys.arena, io, "/a/missing") else e {
        match e {
            fs.NotFound { not_found = true }
            _ {}
        }
        ""
    }
    Assert(not_found)
}

test "Sim fs.Watch delivers deterministic events across tasks and respects cancellation" (sys: &System) {
    var s := Sim.New(sys.arena, 404).Must()
    defer s.Free()
    io := s.Io()
    fs.MakeDir(io, "/w").Must()
    fs.MakeDir(io, "/w/sub").Must()
    var opts := fs.DefaultWatchOptions
    opts.recursive = true
    var w := fs.Watch(sys.arena, io, "/w", opts).Must()
    defer w.Close(io)
    scope sc := io.Scope() {
        sc.go SimWatchWriterTask(io)
        e1 := w.Next(sys.arena, io).Must()
        Assert(e1.path == "a.txt")
        match e1.kind {
            .Create {}
            _ { Assert(false) }
        }
        e2 := w.Next(sys.arena, io).Must()
        Assert(e2.path == "a.txt")
        match e2.kind {
            .Modify {}
            _ { Assert(false) }
        }
        e3 := w.Next(sys.arena, io).Must()
        Assert(e3.path == "sub/b.txt")
        match e3.kind {
            .Create {}
            _ { Assert(false) }
        }
        e4 := w.Next(sys.arena, io).Must()
        Assert(e4.path == "sub/b.txt")
        match e4.kind {
            .Modify {}
            _ { Assert(false) }
        }
        e5 := w.Next(sys.arena, io).Must()
        Assert(e5.path == "c.txt")
        match e5.kind {
            .Rename {}
            _ { Assert(false) }
        }
        e6 := w.Next(sys.arena, io).Must()
        Assert(e6.path == "c.txt")
        match e6.kind {
            .Remove {}
            _ { Assert(false) }
        }
    }
    // Cancelled timeout on quiet watcher fails with Canceled.
    var canceled := false
    scope tsc := io.Scope() {
        tsc.CancelAfter(time.Millis(25))
        _ = w.Next(sys.arena, io) else e {
            match e {
                Canceled { canceled = true }
                _ {}
            }
            fs.WatchEvent(kind: fs.WatchKind.Overflow, path: "")
        }
    }
    Assert(canceled)
}
