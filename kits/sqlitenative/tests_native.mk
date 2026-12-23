// Why: the native layer is a private copy of SQLite's file code that borrows
// the main library's mutexes and allocator. An open that works alone says
// little about threads, refused inputs or the layer beside it.
//
// What: tests of the opens, of both layers in one program, of threads that
// open and write at once, and of every input the opens must refuse.
//
// How: each test works in its own temporary directory on the real disk.

import sqlite
import std.atomic
import std.fs
import std.sim

// WorkDir makes an empty directory of this test's own.
WorkDir(sys: &System): str {
    var draw: [8]u8 = [0; 8]
    sys.io.Random(mut draw).Must()
    var tag: u64 = 0
    for b in draw {
        tag = (tag << 8) | u64(b)
    }
    root := fs.TempDir(sys.arena, sys.io).Must()
    dir := sys.arena.Fmt("{root}/mk-native-{tag}", (root, tag)).Must()
    fs.MakeDir(sys.io, dir).Must()
    return dir
}

// Count is the number a one-value query gives.
Count(sys: &System, db: &sqlite.Db, sql: str): i64 {
    var q := db.Prepare(sys.arena, sys.io, sql).Must()
    defer q.Close()
    Assert(q.Step(sys.io).Must())
    return q.Int(0)
}

// Refusal is the failure of the kit's open for access, which must not succeed.
Refusal(sys: &System, io: Io, path: str, access: sqlite.Access): sqlite.Error {
    db := match access {
        .Create { Open(sys.arena, io, path) else e return e }
        .ReadWrite { OpenExisting(sys.arena, io, path) else e return e }
        .ReadOnly { OpenReadOnly(sys.arena, io, path) else e return e }
    }
    db.Close()
    Panic("the open succeeded")
}

// CannotOpen is SQLITE_CANTOPEN, the low byte of every extended code of its kind.
CannotOpen(e: sqlite.Error): bool {
    code := sqlite.ErrorCode(e) else return false
    return code & 0xFF == 14
}

test "a database written through the native layer opens again in every mode" (sys: &System) {
    dir := WorkDir(sys)
    defer fs.RemoveAll(sys.io.NoCancel(), dir) else {}
    path := sys.arena.Fmt("{dir}/a.db", (dir)).Must()
    {
        db := Open(sys.arena, sys.io, path).Must()
        defer db.Close()
        db.Exec(sys.io, "CREATE TABLE t(x); INSERT INTO t VALUES (1), (2)").Must()
    }
    {
        db := OpenExisting(sys.arena, sys.io, path).Must()
        defer db.Close()
        db.Exec(sys.io, "INSERT INTO t VALUES (3)").Must()
    }
    db := OpenReadOnly(sys.arena, sys.io, path).Must()
    defer db.Close()
    Assert(Count(sys, &db, "SELECT count(*) FROM t") == 3)
    db.Exec(sys.io, "DELETE FROM t") else e {
        Assert(sqlite.ErrorCode(e).Must() & 0xFF == 8)
        return
    }
    Assert(false)
}

test "the default layer and the native layer read one another's file" (sys: &System) {
    dir := WorkDir(sys)
    defer fs.RemoveAll(sys.io.NoCancel(), dir) else {}
    path := sys.arena.Fmt("{dir}/both.db", (dir)).Must()
    {
        db := sqlite.Open(sys.arena, sys.io, path).Must()
        defer db.Close()
        db.Exec(sys.io, "CREATE TABLE t(x); INSERT INTO t VALUES (7)").Must()
    }
    {
        db := Open(sys.arena, sys.io, path).Must()
        defer db.Close()
        db.Exec(sys.io, "UPDATE t SET x = x + 1").Must()
    }
    db := sqlite.Open(sys.arena, sys.io, path).Must()
    defer db.Close()
    Assert(Count(sys, &db, "SELECT x FROM t") == 8)
}

test "the default layer refuses a file that is open through this one, under any name" (sys: &System) {
    dir := WorkDir(sys)
    defer fs.RemoveAll(sys.io.NoCancel(), dir) else {}
    fs.MakeDir(sys.io, sys.arena.Fmt("{dir}/sub", (dir)).Must()).Must()
    path := sys.arena.Fmt("{dir}/a.db", (dir)).Must()
    detour := sys.arena.Fmt("{dir}/sub/../a.db", (dir)).Must()
    first := Open(sys.arena, sys.io, path).Must()
    second := OpenExisting(sys.arena, sys.io, detour).Must()
    first.Exec(sys.io, "CREATE TABLE t(x)").Must()
    tx := first.BeginTx(sys.io, sqlite.TxKind.Immediate).Must()
    Assert(sqlite.IsMisuse(DefaultRefusal(sys, path)))
    Assert(sqlite.IsMisuse(DefaultRefusal(sys, detour)))
    other := sqlite.Open(sys.arena, sys.io, sys.arena.Fmt("{dir}/b.db", (dir)).Must()).Must()
    defer other.Close()
    // ATTACH opens a file as an open does.
    other.Exec(sys.io, sys.arena.Fmt("ATTACH '{path}' AS a", (path)).Must()) else e {
        Assert(sqlite.IsMisuse(e))
        // The refused opens left the first connection's lock in place.
        match second.Exec(sys.io, "INSERT INTO t VALUES (1)") {
            ok(_) { Assert(false) }
            err(busy) { Assert(sqlite.IsBusy(busy)) }
        }
        tx.Abandon()
        first.Close()
        Assert(sqlite.IsMisuse(DefaultRefusal(sys, path)))
        second.Close()
        last := sqlite.Open(sys.arena, sys.io, path).Must()
        last.Close()
        return
    }
    Panic("the ATTACH succeeded")
}

test "this layer refuses a file that is open through the default one, under any name" (sys: &System) {
    dir := WorkDir(sys)
    defer fs.RemoveAll(sys.io.NoCancel(), dir) else {}
    fs.MakeDir(sys.io, sys.arena.Fmt("{dir}/sub", (dir)).Must()).Must()
    path := sys.arena.Fmt("{dir}/a.db", (dir)).Must()
    detour := sys.arena.Fmt("{dir}/sub/../a.db", (dir)).Must()
    {
        first := sqlite.Open(sys.arena, sys.io, detour).Must()
        defer first.Close()
        for access in [sqlite.Access.Create, sqlite.Access.ReadWrite, sqlite.Access.ReadOnly] {
            Assert(sqlite.IsMisuse(Refusal(sys, sys.io, path, access)))
            Assert(sqlite.IsMisuse(Refusal(sys, sys.io, detour, access)))
        }
        // A refused open leaves nothing on the list.
        first.Exec(sys.io, "CREATE TABLE t(x)").Must()
        more := sqlite.Open(sys.arena, sys.io, path).Must()
        more.Close()
    }
    db := Open(sys.arena, sys.io, path).Must()
    defer db.Close()
    Assert(Count(sys, &db, "SELECT count(*) FROM t") == 0)
}

const OpensPerTask: int = 200

// Contend opens and closes path through one layer again and again. mine counts
// its layer's open connections and theirs the other layer's. seen counts the
// opens that worked, and both how often one saw the other layer's beside it.
Contend(
    heap: &Heap,
    io: Io,
    path: str,
    native: bool,
    mine: &atomic.AtomicInt,
    theirs: &atomic.AtomicInt,
    seen: &atomic.AtomicInt,
    both: &atomic.AtomicInt,
) {
    var arena := Arena.New(heap).Must()
    defer arena.Free()
    for _ in 0..OpensPerTask {
        db := (if native { Open(&arena, io, path) } else { sqlite.Open(&arena, io, path) }) else e {
            Assert(sqlite.IsMisuse(e))
            continue
        }
        _ = mine.Add(1)
        _ = seen.Add(1)
        for _ in 0..10 {
            if theirs.Load() != 0 {
                _ = both.Add(1)
            }
            io.Yield().Must()
        }
        _ = mine.Add(-1)
        db.Close()
    }
}

test "opens through both layers at once never both succeed" (sys: &System) {
    dir := WorkDir(sys)
    defer fs.RemoveAll(sys.io.NoCancel(), dir) else {}
    path := sys.arena.Fmt("{dir}/a.db", (dir)).Must()
    here := atomic.AtomicInt.New(0)
    there := atomic.AtomicInt.New(0)
    seen := atomic.AtomicInt.New(0)
    both := atomic.AtomicInt.New(0)
    scope s := sys.io.Scope() {
        for _ in 0..3 {
            s.go Contend(sys.heap, sys.io, path, true, &here, &there, &seen, &both)
            s.go Contend(sys.heap, sys.io, path, false, &there, &here, &seen, &both)
        }
    }
    Assert(both.Load() == 0 && seen.Load() > 0)
}

// DefaultRefusal is the failure of the default layer's open, which must not
// succeed.
DefaultRefusal(sys: &System, path: str): sqlite.Error {
    db := sqlite.Open(sys.arena, sys.io, path) else e return e
    db.Close()
    Panic("the open succeeded")
}

const Writers: int = 8
const RowsPerWriter: int = 25

AddRows(heap: &Heap, io: Io, path: str, failed: &atomic.AtomicInt) {
    var arena := Arena.New(heap) else {
        _ = failed.Add(1)
        return
    }
    defer arena.Free()
    for _ in 0..RowsPerWriter {
        db := OpenExisting(&arena, io, path) else {
            _ = failed.Add(1)
            return
        }
        defer db.Close()
        db.SetBusyTimeout(io, 30_000) else {
            _ = failed.Add(1)
            return
        }
        db.Exec(io, "INSERT INTO t(x) VALUES (1)") else {
            _ = failed.Add(1)
            return
        }
    }
}

test "threads that open, write and close one WAL database at once lose nothing" (sys: &System) {
    dir := WorkDir(sys)
    defer fs.RemoveAll(sys.io.NoCancel(), dir) else {}
    path := sys.arena.Fmt("{dir}/threads.db", (dir)).Must()
    db := Open(sys.arena, sys.io, path).Must()
    defer db.Close()
    db.Exec(sys.io, "PRAGMA journal_mode = WAL; PRAGMA synchronous = OFF; CREATE TABLE t(x)").Must()
    failed := atomic.AtomicInt.New(0)
    scope s := sys.io.Scope() {
        for _ in 0..Writers {
            s.go AddRows(sys.heap, sys.io, path, &failed)
        }
    }
    Assert(failed.Load() == 0)
    Assert(Count(sys, &db, "SELECT count(*) FROM t") == i64(Writers * RowsPerWriter))
}

test "OpenExisting and OpenReadOnly refuse a missing file and create nothing" (sys: &System) {
    dir := WorkDir(sys)
    defer fs.RemoveAll(sys.io.NoCancel(), dir) else {}
    path := sys.arena.Fmt("{dir}/missing.db", (dir)).Must()
    Assert(CannotOpen(Refusal(sys, sys.io, path, sqlite.Access.ReadWrite)))
    Assert(CannotOpen(Refusal(sys, sys.io, path, sqlite.Access.ReadOnly)))
    _ = fs.Stat(sys.io, path) else return
    Assert(false)
}

test "the native layer refuses a simulated Io and OpenVfs an unknown name" (sys: &System) {
    var sm := sim.Sim.New(sys.arena, 1).Must()
    defer sm.Free()
    Assert(sqlite.IsMisuse(Refusal(sys, sm.Io(), "a.db", sqlite.Access.Create)))
    db := sqlite.OpenVfs(
        sys.arena,
        sys.io,
        ":memory:",
        sqlite.Access.Create,
        "no-such-layer",
    ) else e {
        Assert(sqlite.IsMisuse(e))
        return
    }
    db.Close()
    Assert(false)
}

test "a path whose journal Windows could not open is refused before a file exists" (sys: &System) {
    if Target.os != Os.Windows {
        return
    }
    dir := WorkDir(sys)
    defer fs.RemoveAll(sys.io.NoCancel(), dir) else {}
    whole := fs.RealPath(sys.arena, sys.io, dir).Must()
    for extra in [0, 1] {
        // The path's own length, so that 251 units pass and 252 do not. The
        // name is two-byte characters, which count as one unit each.
        var name := Text.New(sys.arena)
        for _ in 0..251 + extra - whole.Len() - 1 {
            name.Push("ü").Must()
        }
        path := sys.arena.Fmt("{whole}/{name}", (whole, name: name.Str())).Must()
        if extra == 0 {
            db := Open(sys.arena, sys.io, path).Must()
            db.Exec(sys.io, "CREATE TABLE t(x)").Must()
            db.Close()
        } else {
            Assert(CannotOpen(Refusal(sys, sys.io, path, sqlite.Access.Create)))
            _ = fs.Stat(sys.io, path) else continue
            Assert(false)
        }
    }
}
