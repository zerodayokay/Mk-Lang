// Why: a backup runs beside writers, and whatever stops it must not leave a file
// that looks like one.
//
// What: Db.BackupTo of a database in memory and on disk, with writes between
// steps through the same and another connection, and every refusal: a taken
// name, options out of range, an open transaction, a cancel and a full disk.
//
// How: each check reads the copy back and lists the directory, on the real disk
// and in a simulation.

import std.fs
import std.sim
import std.time

// Filled opens a database at path with 400 rows of 1,000 bytes, about 100 pages.
Filled(a: &Arena, io: Io, path: str): Db {
    conn := Open(a, io, path).Must()
    conn.Exec(io, "CREATE TABLE t(x INTEGER PRIMARY KEY, pad BLOB NOT NULL)").Must()
    conn.Exec(
        io,
        "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 400) INSERT INTO t SELECT i, zeroblob(1000) FROM n",
    ).Must()
    return conn
}

// CheckCopy asserts that the database at path is sound and has rows rows.
CheckCopy(a: &Arena, io: Io, path: str, rows: i64) {
    conn := OpenReadOnly(a, io, path).Must()
    defer conn.Close()
    var q := conn.Prepare(
        a,
        io,
        "SELECT (SELECT count(*) FROM t), integrity_check FROM pragma_integrity_check",
    ).Must()
    defer q.Close()
    Assert(q.Step(io).Must())
    Assert(q.ExactInt(0).Must() == rows)
    Assert(q.ExactStr(1).Must() == "ok")
}

// Names counts the directory entries of dir.
Names(a: &Arena, io: Io, dir: str): int {
    var d := fs.Dir.Open(io, dir).Must()
    defer d.Close()
    var n := 0
    for {
        _ = d.Next(a, io).Must() else return n
        n += 1
    }
}

// SmallSteps is the default with three pages a step, about 40 steps for Filled.
SmallSteps(): BackupOptions {
    var o := DefaultBackupOptions
    o.step_pages = 3
    return o
}

test "BackupTo copies a database in memory and one in WAL mode to a new file" (sys: &System) {
    var sm := sim.Sim.New(sys.arena, 1).Must()
    defer sm.Free()
    io := sm.Io()
    a := sys.arena
    fs.MakeDir(io, "d").Must()
    opts := SmallSteps()
    mem := Filled(a, io, ":memory:")
    defer mem.Close()
    mem.Exec(io, "PRAGMA user_version = 5; PRAGMA application_id = 6").Must()
    mem.BackupTo(a, io, "d/mem.db", &opts).Must()
    CheckCopy(a, io, "d/mem.db", 400)
    Assert(Names(a, io, "d") == 1)

    wal := Filled(a, io, "wal.db")
    defer wal.Close()
    wal.EnableWal(io, SyncMode.Full).Must()
    wal.Exec(io, "INSERT INTO t VALUES (1000, x'01')").Must()
    wal.BackupTo(a, io, "d/wal.db", &DefaultBackupOptions).Must()
    Assert(Names(a, io, "d") == 2)
    CheckCopy(a, io, "d/wal.db", 401)

    copy := Open(a, io, "d/mem.db").Must()
    defer copy.Close()
    got := copy.Settings(io).Must()
    Assert(got.user_version == 5 && got.application_id == 6)
}

test "BackupTo copies an empty database and every page size" (sys: &System) {
    var sm := sim.Sim.New(sys.arena, 8).Must()
    defer sm.Free()
    io := sm.Io()
    a := sys.arena
    fs.MakeDir(io, "d").Must()
    empty := Open(a, io, "empty.db").Must()
    defer empty.Close()
    empty.BackupTo(a, io, "d/empty.db", &DefaultBackupOptions).Must()
    CheckPages(a, io, "d/empty.db", 4096, 0)
    for size in [512, 4096, 65_536] {
        src := Open(a, io, a.Fmt("{size}.db", (size)).Must()).Must()
        defer src.Close()
        src.Exec(io, a.Fmt("PRAGMA page_size = {size}; CREATE TABLE t(x)", (size)).Must()).Must()
        src.Exec(io, "PRAGMA journal_mode = WAL; INSERT INTO t VALUES (zeroblob(100000))").Must()
        path := a.Fmt("d/{size}.db", (size)).Must()
        src.BackupTo(a, io, path, &DefaultBackupOptions).Must()
        CheckPages(a, io, path, size, 1)
    }
    Assert(Names(a, io, "d") == 4)
}

// CheckPages asserts the page size and the number of tables of the database at
// path.
CheckPages(a: &Arena, io: Io, path: str, size: int, tables: i64) {
    conn := Open(a, io, path).Must()
    defer conn.Close()
    var q := conn.Prepare(
        a,
        io,
        "SELECT page_size, (SELECT count(*) FROM sqlite_schema) FROM pragma_page_size",
    ).Must()
    defer q.Close()
    Assert(q.Step(io).Must())
    Assert(q.ExactInt(0).Must() == i64(size) && q.ExactInt(1).Must() == tables)
}

// AddRows writes n rows through conn while a backup of it runs.
AddRows(conn: &Db, io: Io, n: int) {
    for i in 0..n {
        conn.Exec(io, "INSERT INTO t(pad) VALUES (zeroblob(1000))").Must()
        if i % 4 == 0 {
            io.Yield().Must()
        }
    }
}

test "BackupTo goes on while tasks write through the same connection" (sys: &System) {
    var sm := sim.Sim.New(sys.arena, 2).Must()
    defer sm.Free()
    io := sm.Io()
    a := sys.arena
    conn := Filled(a, io, "live.db")
    defer conn.Close()
    var opts := SmallSteps()
    // Writes through the source connection reach the copy, so nothing restarts.
    opts.max_restarts = 0
    scope s := io.Scope() {
        s.go AddRows(&conn, io, 40)
        conn.BackupTo(a, io, "copy.db", &opts).Must()
    }
    var q := OpenReadOnly(a, io, "copy.db").Must()
    defer q.Close()
    var st := q.Prepare(
        a,
        io,
        "SELECT count(*), (SELECT integrity_check FROM pragma_integrity_check) FROM t",
    ).Must()
    defer st.Close()
    Assert(st.Step(io).Must())
    // More than the 400 rows at the start, so writes came in between.
    Assert(st.ExactInt(0).Must() > 400 && st.ExactInt(0).Must() <= 440)
    Assert(st.ExactStr(1).Must() == "ok")
}

test "BackupTo ends with Busy when another connection keeps changing the database" (sys: &System) {
    for wal in [true, false] {
        var sm := sim.Sim.New(sys.arena, 3).Must()
        defer sm.Free()
        io := sm.Io()
        a := sys.arena
        fs.MakeDir(io, "d").Must()
        conn := Filled(a, io, "live.db")
        defer conn.Close()
        if wal {
            conn.EnableWal(io, SyncMode.Normal).Must()
        }
        Assert(conn.Settings(io).Must().journal == (if wal { JournalMode.Wal } else { JournalMode.Delete }))
        other := Open(a, io, "live.db").Must()
        defer other.Close()
        // A wait for the other connection's lock is not the Busy meant here.
        conn.SetBusyTimeout(io, 60_000).Must()
        var opts := SmallSteps()
        opts.step_pages = 1
        opts.max_restarts = 0
        scope s := io.Scope() {
            s.go AddRows(&other, io, 60)
            conn.BackupTo(a, io, "d/copy.db", &opts) else e {
                Assert(IsBusy(AsError(e).Must()))
            }
        }
        Assert(Names(a, io, "d") == 0)
        conn.BackupTo(a, io, "d/copy.db", &opts).Must()
        CheckCopy(a, io, "d/copy.db", 460)
    }
}

test "BackupTo waits one busy timeout for another connection's lock, each time" (sys: &System) {
    var sm := sim.Sim.New(sys.arena, 9).Must()
    defer sm.Free()
    io := sm.Io()
    a := sys.arena
    fs.MakeDir(io, "d").Must()
    conn := Filled(a, io, "src.db")
    defer conn.Close()
    conn.SetBusyTimeout(io, 1_000).Must()
    other := Open(a, io, "src.db").Must()
    defer other.Close()
    tx := other.BeginTx(io, TxKind.Exclusive).Must()
    defer tx.Abandon()
    // Each restart takes at least 1 us, so trying again after Busy takes seconds more.
    var opts := DefaultBackupOptions
    opts.max_restarts = 3_000_000
    // The second backup waits as long as the first, although no statement ran between them.
    for _ in 0..2 {
        start := time.Now(io)
        match conn.BackupTo(a, io, "d/a.db", &opts) {
            ok(_) { Assert(false) }
            err(e) { Assert(IsBusy(AsError(e).Must())) }
        }
        waited := time.Now(io).Since(start).Nanos()
        Assert(waited > 900_000_000 && waited < 2_000_000_000)
    }
    Assert(Names(a, io, "d") == 0)
}

test "BackupTo refuses what it cannot do and leaves nothing behind" (sys: &System) {
    var sm := sim.Sim.New(sys.arena, 4).Must()
    defer sm.Free()
    io := sm.Io()
    a := sys.arena
    fs.MakeDir(io, "d").Must()
    conn := Filled(a, io, "src.db")
    defer conn.Close()

    fs.WriteAll(io, "d/taken", "keep".AsBytes()).Must()
    match conn.BackupTo(a, io, "d/taken", &DefaultBackupOptions) {
        err(fs.Exists) {}
        _ { Assert(false) }
    }
    Assert(fs.ReadText(a, io, "d/taken").Must() == "keep")

    var bad := DefaultBackupOptions
    bad.step_pages = 0
    match conn.BackupTo(a, io, "d/a.db", &bad) {
        ok(_) { Assert(false) }
        err(e) { Assert(IsMisuse(AsError(e).Must())) }
    }
    bad = DefaultBackupOptions
    bad.max_restarts = -1
    match conn.BackupTo(a, io, "d/a.db", &bad) {
        ok(_) { Assert(false) }
        err(e) { Assert(IsMisuse(AsError(e).Must())) }
    }

    match conn.BackupTo(a, io, "none/a.db", &DefaultBackupOptions) {
        err(fs.NotFound) {}
        _ { Assert(false) }
    }

    conn.BeginImmediate(io).Must()
    conn.Exec(io, "DELETE FROM t WHERE x = 1").Must()
    match conn.BackupTo(a, io, "d/a.db", &DefaultBackupOptions) {
        ok(_) { Assert(false) }
        err(e) { Assert(IsBusy(AsError(e).Must())) }
    }
    conn.Rollback(io).Must()

    // The first write of the copy, then the flush at the end.
    for op in [sim.Op.Write, sim.Op.Sync] {
        sm.FailNext(op, sim.Fault.NoSpace)
        match conn.BackupTo(a, io, "d/a.db", &DefaultBackupOptions) {
            ok(_) { Assert(false) }
            err(_) {}
        }
    }

    scope s := io.Scope() {
        s.Cancel()
        match conn.BackupTo(a, io, "d/a.db", &DefaultBackupOptions) {
            ok(_) { Assert(false) }
            err(_) {}
        }
    }
    Assert(Names(a, io, "d") == 1)
    conn.BackupTo(a, io, "d/a.db", &DefaultBackupOptions).Must()
    CheckCopy(a, io, "d/a.db", 400)
}

// CreateLater makes a file at path when others have run a few times.
CreateLater(io: Io, path: str) {
    for _ in 0..5 {
        io.Yield().Must()
    }
    fs.WriteAll(io, path, "keep".AsBytes()).Must()
}

test "BackupTo refuses every name SQLite would read, also one that appears meanwhile" (sys: &System) {
    var sm := sim.Sim.New(sys.arena, 6).Must()
    defer sm.Free()
    io := sm.Io()
    a := sys.arena
    fs.MakeDir(io, "d").Must()
    conn := Filled(a, io, "src.db")
    defer conn.Close()
    opts := SmallSteps()
    for tail in ["", "-wal", "-shm", "-journal"] {
        name := a.Fmt("d/a.db{tail}", (tail)).Must()
        for early in [true, false] {
            scope s := io.Scope() {
                if early {
                    fs.WriteAll(io, name, "keep".AsBytes()).Must()
                } else {
                    s.go CreateLater(io, name)
                }
                match conn.BackupTo(a, io, "d/a.db", &opts) {
                    err(fs.Exists) {}
                    _ { Assert(false) }
                }
            }
            Assert(fs.ReadText(a, io, name).Must() == "keep")
            Assert(Names(a, io, "d") == 1)
            fs.Remove(io, name).Must()
        }
    }
    conn.BackupTo(a, io, "d/a.db", &opts).Must()
    CheckCopy(a, io, "d/a.db", 400)
}

// FreshPath is a path on the real disk that nothing else uses.
FreshPath(sys: &System): str {
    var draw: [8]u8 = [0; 8]
    sys.io.Random(mut draw).Must()
    var tag: u64 = 0
    for b in draw {
        tag = (tag << 8) | u64(b)
    }
    root := fs.TempDir(sys.arena, sys.io).Must()
    return sys.arena.Fmt("{root}/mk-backup-{tag}.db", (root, tag)).Must()
}

test "BackupTo refuses a link to nothing and keeps it" (sys: &System) {
    path := FreshPath(sys)
    // Windows lets only some users make a link.
    fs.Symlink(sys.io, "nowhere", path) else return
    defer fs.Remove(sys.io.NoCancel(), path) else {}
    conn := Open(sys.arena, sys.io, ":memory:").Must()
    defer conn.Close()
    match conn.BackupTo(sys.arena, sys.io, path, &DefaultBackupOptions) {
        err(fs.Exists) {}
        _ { Assert(false) }
    }
    Assert(fs.StatLink(sys.io, path).Must().kind == fs.Kind.Link)
}

test "BackupTo refuses a source whose file layer keeps its files in memory" (sys: &System) {
    path := FreshPath(sys)
    conn := OpenVfs(sys.arena, sys.io, "/src", Access.Create, "memdb").Must()
    defer conn.Close()
    conn.Exec(sys.io, "CREATE TABLE t(x); INSERT INTO t VALUES (1)").Must()
    match conn.BackupTo(sys.arena, sys.io, path, &DefaultBackupOptions) {
        err(fs.Unsupported) {}
        _ { Assert(false) }
    }
    match fs.StatLink(sys.io, path) {
        err(fs.NotFound) {}
        _ { Assert(false) }
    }
}

// RunBackup sets result to 0 for a finished backup, 1 for a cancelled one and 2
// for any other failure.
RunBackup(conn: &Db, heap: &Heap, io: Io, path: str, result: mut int) {
    var arena := Arena.New(heap).Must()
    defer arena.Free()
    opts := SmallSteps()
    *result = match conn.BackupTo(&arena, io, path, &opts) {
        ok(_) { 0 }
        err(e) {
            known := AsError(e) else return
            if IsCanceled(known) { 1 } else { 2 }
        }
    }
}

test "a cancel stops BackupTo between two steps and removes the file" (sys: &System) {
    var sm := sim.Sim.New(sys.arena, 5).Must()
    defer sm.Free()
    io := sm.Io()
    a := sys.arena
    fs.MakeDir(io, "d").Must()
    conn := Filled(a, io, "src.db")
    defer conn.Close()
    var stopped := false
    for turns in 1..40 {
        var result := -1
        scope s := io.Scope() {
            s.go RunBackup(&conn, sys.heap, io, "d/a.db", mut result)
            for _ in 0..turns {
                io.Yield().Must()
            }
            s.Cancel()
        }
        if result == 0 {
            fs.Remove(io, "d/a.db").Must()
        } else {
            Assert(result == 1)
            stopped = true
        }
        Assert(Names(a, io, "d") == 0)
    }
    Assert(stopped)
}
