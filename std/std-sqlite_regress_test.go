// Why: concurrent std.sim SQLite tasks, simultaneous Blob/Str borrows on one
// Stmt, Stmt.Reset of a partially stepped DML RETURNING statement, and parent
// directory sync failures in FSync must each preserve memory safety, Io
// isolation, and ACID error reporting.
// What: TestStdSqlite_SimConcurrency, TestStdSqlite_ColumnSafety,
// TestStdSqlite_ResetReturning, TestStdSqlite_DirSyncFault, and
// TestStdSqlite_RegressLinux.
// How: builds and runs Mk programs against SQLite compiled with
// SQLITE_THREADSAFE=2, verifying carrier-migration-safe CallRegistry keying,
// reallocation-free Stmt.Blob/Str coexistence, Io-routed Stmt.Reset, and
// IoErrDirFsync propagation on DirSync failure.

package std

import (
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

const simConcurrencyProgram = `import std.atomic
import std.db.sqlite
import std.fs
import std.sim

const SimWrites: i64 = 60
const SimReaders: int = 4
const SimReadsPerWorker: int = 60

SimWriter(pool: &sqlite.WalPool, heap: &Heap, io: Io, errs: &atomic.AtomicInt) {
    var arena := Arena.New(heap) else {
        _ = errs.Add(1)
        return
    }
    defer arena.Free()
    var i: i64 = 1
    for i <= SimWrites {
        arena.Reset()
        conn := pool.Writer(io) else {
            _ = errs.Add(1)
            return
        }
        db := conn.Db()
        db.BeginImmediate(io) else {
            conn.Release()
            _ = errs.Add(1)
            return
        }
        var ins := db.Prepare(&arena, io, "INSERT INTO items(id, val) VALUES (?1, ?2)") else {
            db.Rollback(io) else {}
            conn.Release()
            _ = errs.Add(1)
            return
        }
        ins.BindInt(1, i) else {
            ins.Close()
            db.Rollback(io) else {}
            conn.Release()
            _ = errs.Add(1)
            return
        }
        ins.BindInt(2, i) else {
            ins.Close()
            db.Rollback(io) else {}
            conn.Release()
            _ = errs.Add(1)
            return
        }
        _ = ins.Step(io) else {
            ins.Close()
            db.Rollback(io) else {}
            conn.Release()
            _ = errs.Add(1)
            return
        }
        ins.Close()
        db.Commit(io) else {
            db.Rollback(io) else {}
            conn.Release()
            _ = errs.Add(1)
            return
        }
        conn.Release()
        io.Yield() else {}
        i += 1
    }
}

SimReader(pool: &sqlite.WalPool, heap: &Heap, io: Io, reads: &atomic.AtomicInt, errs: &atomic.AtomicInt) {
    var arena := Arena.New(heap) else {
        _ = errs.Add(1)
        return
    }
    defer arena.Free()
    var prev: i64 = 0
    for _ in 0..SimReadsPerWorker {
        arena.Reset()
        conn := pool.Reader(io) else {
            _ = errs.Add(1)
            return
        }
        var st := conn.Db().Prepare(&arena, io, "SELECT count(*), coalesce(sum(val), 0) FROM items") else {
            conn.Release()
            _ = errs.Add(1)
            return
        }
        ok := st.Step(io) else {
            st.Close()
            conn.Release()
            _ = errs.Add(1)
            return
        }
        if !ok {
            st.Close()
            conn.Release()
            _ = errs.Add(1)
            return
        }
        cnt := st.Int(0)
        sum := st.Int(1)
        st.Close()
        conn.Release()
        if cnt < prev || sum != cnt * (cnt + 1) / 2 {
            _ = errs.Add(1)
            return
        }
        prev = cnt
        _ = reads.Add(1)
        io.Yield() else {}
    }
}

RunSimWalPool(heap: &Heap, a: &Arena, io: Io): sqlite.Error!(errs: i64, reads: i64, cnt: i64, sum: i64, ic: str) from a {
    var opts := sqlite.DefaultWalOptions
    opts.readers = SimReaders
    opts.sync = sqlite.SyncMode.Full
    opts.busy_timeout_ms = 5000
    pool := try sqlite.WalPool.Open(heap, a, io, "sim_wal.db", &opts)
    defer pool.Close()
    w := try pool.Writer(io)
    w.Db().Exec(io, "CREATE TABLE items(id INTEGER PRIMARY KEY, val INTEGER NOT NULL)") else e {
        w.Release()
        fail e
    }
    w.Release()
    errs := atomic.AtomicInt.New(0)
    reads := atomic.AtomicInt.New(0)
    scope s := io.Scope() {
        s.go SimWriter(&pool, heap, io, &errs)
        for _ in 0..SimReaders {
            s.go SimReader(&pool, heap, io, &reads, &errs)
        }
    }
    rc := try pool.Reader(io)
    defer rc.Release()
    var q := try rc.Db().Prepare(a, io, "SELECT count(*), sum(val) FROM items")
    defer q.Close()
    _ = try q.Step(io)
    cnt := q.Int(0)
    sum := q.Int(1)
    var icq := try rc.Db().Prepare(a, io, "PRAGMA integrity_check")
    defer icq.Close()
    _ = try icq.Step(io)
    ic := try a.Dup(icq.Str(0))
    return (errs: errs.Load(), reads: reads.Load(), cnt: cnt, sum: sum, ic: ic)
}

RunSeed(heap: &Heap, a: &Arena, seed: u64): sqlite.Error|fs.Error|OutOfMemory!(errs: i64, reads: i64, cnt: i64, sum: i64, ic: str, db: []u8) from a {
    var sm := try sim.Sim.New(a, seed)
    defer sm.Free()
    io := sm.Io()
    res := try RunSimWalPool(heap, a, io)
    raw_db := try fs.ReadBytes(a, io, "sim_wal.db")
    return (errs: res.errs, reads: res.reads, cnt: res.cnt, sum: res.sum, ic: res.ic, db: raw_db)
}

SameBytes(a: []u8, b: []u8): bool {
    if a.Len() != b.Len() {
        return false
    }
    for i in 0..a.Len() {
        if a[i] != b[i] {
            return false
        }
    }
    return true
}

export Main(sys: &System): sqlite.Error|fs.Error|OutOfMemory|WriteError!void {
    r1 := try RunSeed(sys.heap, sys.arena, 777)
    r2 := try RunSeed(sys.heap, sys.arena, 777)
    same := SameBytes(r1.db, r2.db) && r1.db.Len() >= 4096
    try sys.Print("errs {e} reads {rd} final {c}/{s} ic {ic} det {d}\n", (
        e: r1.errs + r2.errs,
        rd: r1.reads,
        c: r1.cnt,
        s: r1.sum,
        ic: r1.ic,
        d: same,
    ))
}
`

const simConcurrencyWant = "errs 0 reads 240 final 60/1830 ic ok det true\n"

const columnSafetyProgram = `import std.db.sqlite

const BlobSize: int = 4096

ChurnAllocator(db: &sqlite.Db, a: &Arena, io: Io): sqlite.Error!void {
    var fill: [BlobSize]u8 = [0xAA; BlobSize]
    var i := 0
    for i < 8 {
        var tmp := try db.Prepare(a, io, "SELECT ?1")
        defer tmp.Close()
        try tmp.BindBlob(1, fill[..])
        _ = try tmp.Step(io)
        _ = tmp.Blob(0)
        i += 1
    }
}

AllZero(b: []u8): bool {
    if b.Len() != BlobSize {
        return false
    }
    for i in 0..b.Len() {
        if b[i] != 0 {
            return false
        }
    }
    return true
}

BytesMatch(a: []u8, b: []u8): bool {
    if a.Len() != b.Len() {
        return false
    }
    for i in 0..a.Len() {
        if a[i] != b[i] {
            return false
        }
    }
    return true
}

export Main(sys: &System): sqlite.Error|OutOfMemory|WriteError!void {
    db := try sqlite.Open(sys.arena, sys.io, ":memory:")
    defer db.Close()

    // 1. zeroblob(4096): hold b := Blob(0) live across Str(0) and allocator churn.
    var st1 := try db.Prepare(sys.arena, sys.io, "SELECT zeroblob(4096)")
    defer st1.Close()
    Assert(try st1.Step(sys.io))
    b1 := st1.Blob(0)
    s1 := st1.Str(0)
    try ChurnAllocator(&db, sys.arena, sys.io)
    zero_ok := AllZero(b1) && s1.Len() == BlobSize && AllZero(s1.AsBytes())

    // 2. randomblob(4096): hold b := Blob(0) live across Str(0) and allocator churn.
    var st2 := try db.Prepare(sys.arena, sys.io, "SELECT randomblob(4096)")
    defer st2.Close()
    Assert(try st2.Step(sys.io))
    b2 := st2.Blob(0)
    saved := try sys.arena.Slice[u8](BlobSize)
    for i in 0..BlobSize {
        saved[i] = b2[i]
    }
    _ = st2.Str(0)
    try ChurnAllocator(&db, sys.arena, sys.io)
    rand_ok := BytesMatch(b2, saved[..])

    // 3. CAST(zeroblob(4096) AS TEXT): hold b := Blob(0) across Str(0) and churn.
    var st3 := try db.Prepare(sys.arena, sys.io, "SELECT CAST(zeroblob(4096) AS TEXT)")
    defer st3.Close()
    Assert(try st3.Step(sys.io))
    b3 := st3.Blob(0)
    s3 := st3.Str(0)
    try ChurnAllocator(&db, sys.arena, sys.io)
    cast_ok := AllZero(b3) && s3.Len() == BlobSize && AllZero(s3.AsBytes())

    // 4. Both orders on INT, FLOAT, TEXT, BLOB + Int/Float reads.
    var st4 := try db.Prepare(sys.arena, sys.io, "SELECT 123456789, 3.5, 'hello world', X'616263'")
    defer st4.Close()
    Assert(try st4.Step(sys.io))
    bi := st4.Blob(0)
    si := st4.Str(0)
    sf := st4.Str(1)
    bf := st4.Blob(1)
    bt := st4.Blob(2)
    st := st4.Str(2)
    sb := st4.Str(3)
    bb := st4.Blob(3)
    vi := st4.Int(0)
    vf := st4.Float(1)
    try ChurnAllocator(&db, sys.arena, sys.io)
    mix_ok := si == "123456789" && BytesMatch(bi, "123456789".AsBytes()) &&
        sf == "3.5" && BytesMatch(bf, "3.5".AsBytes()) &&
        st == "hello world" && BytesMatch(bt, "hello world".AsBytes()) &&
        sb == "abc" && BytesMatch(bb, "abc".AsBytes()) &&
        vi == 123456789 && vf == 3.5

    // 5. UTF-16 database: Blob(0) held live across Str(0) must not reallocate.
    db16 := try sqlite.Open(sys.arena, sys.io, ":memory:")
    defer db16.Close()
    try db16.Exec(sys.io, "PRAGMA encoding = 'UTF-16'; CREATE TABLE u(t TEXT); INSERT INTO u VALUES ('café 🚀');")
    var st5 := try db16.Prepare(sys.arena, sys.io, "SELECT t FROM u")
    defer st5.Close()
    Assert(try st5.Step(sys.io))
    b5 := st5.Blob(0)
    s5 := st5.Str(0)
    try ChurnAllocator(&db16, sys.arena, sys.io)
    u16_ok := s5 == "café 🚀" && BytesMatch(b5, "café 🚀".AsBytes())

    try sys.Print("zero {z} rand {r} cast {c} mix {m} u16 {u}\n", (
        z: zero_ok,
        r: rand_ok,
        c: cast_ok,
        m: mix_ok,
        u: u16_ok,
    ))
}
`

const columnSafetyWant = "zero true rand true cast true mix true u16 true\n"

const resetReturningProgram = `import std.db.sqlite
import std.fs
import std.sim

RunResetTest(a: &Arena, io: Io): sqlite.Error!str from a {
    db := try sqlite.Open(a, io, "ret.db")
    defer db.Close()
    try db.Exec(io, "PRAGMA journal_mode=DELETE; PRAGMA synchronous=FULL; CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT NOT NULL);")
    var st := try db.Prepare(a, io, "INSERT INTO t(v) VALUES ('a'), ('b'), ('c') RETURNING id")
    defer st.Close()
    Assert(try st.Step(io))
    first_id := st.Int(0)
    // Reset while the statement is partially stepped and the rollback journal
    // is active, inside a cancelled scope: Stmt.Reset must route VFS I/O
    // through self.io.NoCancel() and cleanly delete ret.db-journal in std.sim.
    scope c := io.Scope() {
        c.Cancel()
        st.Reset()
    }
    var journal_gone := false
    _ = fs.Stat(io, "ret.db-journal") else e {
        journal_gone = match e {
            fs.NotFound { true }
            _ { false }
        }
    }
    var q := try db.Prepare(a, io, "SELECT count(*) FROM t")
    defer q.Close()
    _ = try q.Step(io)
    cnt := q.Int(0)
    var ic := try db.Prepare(a, io, "PRAGMA integrity_check")
    defer ic.Close()
    _ = try ic.Step(io)
    return try a.Fmt("id {i} gone {g} cnt {c} ic {ic}\n", (i: first_id, g: journal_gone, c: cnt, ic: ic.Str(0)))
}

export Main(sys: &System): sqlite.Error|OutOfMemory|WriteError!void {
    var sm := try sim.Sim.New(sys.arena, 19)
    defer sm.Free()
    out := try RunResetTest(sys.arena, sm.Io())
    try sys.Print("{o}", (o: out))
}
`

const resetReturningWant = "id 1 gone true cnt 3 ic ok\n"

const dirSyncFaultProgram = `import std.db.sqlite
import std.sim

const RecordHeader: int = 41
const OpCallDirSync: u8 = 109 // OCall (64) + core.IoOpDirSync (45)
const ErrOffset: int = 17
const LenOffset: int = 33
const SysErrNoSpace: u8 = 7

ReadU64LE(b: []u8, off: int): int {
    var v: u64 = 0
    for i in 0..8 {
        v = v | (u64(b[off + i]) << (i * 8))
    }
    return Cast[int](v)
}

CountDirSyncs(tape: []u8): int {
    var off := 0
    var count := 0
    for off + RecordHeader <= tape.Len() {
        op := tape[off]
        n := ReadU64LE(tape, off + LenOffset)
        if op == OpCallDirSync {
            count += 1
        }
        off += RecordHeader + n
    }
    return count
}

PatchFirstDirSyncErr(tape: mut []u8): bool {
    var off := 0
    for off + RecordHeader <= tape.Len() {
        op := tape[off]
        n := ReadU64LE(tape[..], off + LenOffset)
        if op == OpCallDirSync {
            tape[off + ErrOffset] = SysErrNoSpace
            return true
        }
        off += RecordHeader + n
    }
    return false
}

RunWalCommits(a: &Arena, io: Io): sqlite.Error!void {
    db := try sqlite.Open(a, io, "ds.db")
    defer db.Close()
    try db.EnableWal(io, sqlite.SyncMode.Full)
    try db.Exec(io, "CREATE TABLE t(x INT)")
    try db.Exec(io, "INSERT INTO t VALUES (1)")
    try db.Exec(io, "INSERT INTO t VALUES (2)")
}

export Main(sys: &System): sqlite.Error|OutOfMemory|WriteError!void {
    var sm := try sim.Sim.New(sys.arena, 101)
    defer sm.Free()
    var rec := try sim.Recorder.New(sm.Io())
    defer rec.Free()
    try RunWalCommits(sys.arena, rec.Io())
    raw_log := try rec.Log(sys.arena)
    dirsyncs := CountDirSyncs(raw_log)
    mut_log := try sys.arena.Slice[u8](raw_log.Len())
    for i in 0..raw_log.Len() {
        mut_log[i] = raw_log[i]
    }
    patched := PatchFirstDirSyncErr(mut_log)
    var rep := try sim.Replayer.New(mut_log[..])
    defer rep.Free()
    var got_code: i32 = 0
    RunWalCommits(sys.arena, rep.Io()) else e {
        got_code = match e {
            sqlite.Sqlite(code) { code }
            _ { -1 }
        }
    }
    try sys.Print("dirsyncs {ds} patched {p} code {c}\n", (ds: dirsyncs, p: patched, c: got_code))
}
`

// 2 DirSyncs across 3 WAL commits + Close: once on WAL creation FSync (cleared
// after success, so commits 2 and 3 do not re-sync) and once on VDelete at Close.
const dirSyncFaultWant = "dirsyncs 2 patched true code 1290\n"

// TestStdSqlite_SimConcurrency verifies concurrent multi-task WalPool access
// strictly under std.sim across multiple carriers with zero host files.
func TestStdSqlite_SimConcurrency(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("the program is built for x86_64-windows")
	}
	for _, flags := range [][]string{nil, {"--release"}} {
		r := newSqliteRoot(t, simConcurrencyProgram, true, "[]")
		if got := r.run(t, flags...); got != simConcurrencyWant {
			t.Errorf("sim concurrency %v:\ngot:\n%s\nwant:\n%s", flags, got, simConcurrencyWant)
		}
		entries, err := os.ReadDir(r.pkg)
		if err != nil {
			t.Fatal(err)
		}
		for _, e := range entries {
			if strings.Contains(e.Name(), ".db") {
				t.Errorf("std.sim concurrency test leaked host file %s in %s", e.Name(), filepath.ToSlash(r.pkg))
			}
		}
	}
}

// TestStdSqlite_ColumnSafety verifies holding Stmt.Blob and Stmt.Str slices
// simultaneously on the same column never triggers SQLite reallocation UAF.
func TestStdSqlite_ColumnSafety(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("the program is built for x86_64-windows")
	}
	for _, flags := range [][]string{nil, {"--release"}} {
		r := newSqliteRoot(t, columnSafetyProgram, true, "[]")
		if got := r.run(t, flags...); got != columnSafetyWant {
			t.Errorf("column safety %v:\ngot:\n%s\nwant:\n%s", flags, got, columnSafetyWant)
		}
	}
}

// TestStdSqlite_ResetReturning verifies Stmt.Reset of a partially stepped
// INSERT ... RETURNING statement routes journal deletion through self.io.
func TestStdSqlite_ResetReturning(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("the program is built for x86_64-windows")
	}
	for _, flags := range [][]string{nil, {"--release"}} {
		r := newSqliteRoot(t, resetReturningProgram, true, "[]")
		if got := r.run(t, flags...); got != resetReturningWant {
			t.Errorf("reset returning %v:\ngot:\n%s\nwant:\n%s", flags, got, resetReturningWant)
		}
		entries, err := os.ReadDir(r.pkg)
		if err != nil {
			t.Fatal(err)
		}
		for _, e := range entries {
			if strings.Contains(e.Name(), ".db") {
				t.Errorf("reset returning test leaked host file %s in %s", e.Name(), filepath.ToSlash(r.pkg))
			}
		}
	}
}

// TestStdSqlite_DirSyncFault verifies FSync propagates parent directory sync
// failures as SQLITE_IOERR_DIR_FSYNC (1290) instead of swallowing them.
func TestStdSqlite_DirSyncFault(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("the program is built for x86_64-windows")
	}
	for _, flags := range [][]string{nil, {"--release"}} {
		r := newSqliteRoot(t, dirSyncFaultProgram, true, "[]")
		if got := r.run(t, flags...); got != dirSyncFaultWant {
			t.Errorf("dirsync fault %v:\ngot:\n%s\nwant:\n%s", flags, got, dirSyncFaultWant)
		}
	}
}

// TestStdSqlite_RegressLinux runs all four regression tests on Linux x86_64
// inside WSL at dev and release.
func TestStdSqlite_RegressLinux(t *testing.T) {
	needWSL(t)
	cases := []struct {
		name, src, want string
	}{
		{"sim_concurrency", simConcurrencyProgram, simConcurrencyWant},
		{"column_safety", columnSafetyProgram, columnSafetyWant},
		{"reset_returning", resetReturningProgram, resetReturningWant},
		{"dirsync_fault", dirSyncFaultProgram, dirSyncFaultWant},
	}
	for _, flags := range [][]string{nil, {"--release"}} {
		for _, c := range cases {
			exe := buildSqliteLinux(t, c.src, flags...)
			out, stderr, code := runWSL(t, exe, nil)
			if code != 0 || out != c.want {
				t.Errorf("linux %s %v: exit %d\nstdout:\n%s\nstderr:\n%s\nwant:\n%s", c.name, flags, code, out, stderr, c.want)
			}
		}
	}
}
