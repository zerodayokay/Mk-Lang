// Why: SQL from callers outside a program's trust must not reach outside the
// database file, change connection settings, run more statements than it was
// handed, or leave a transaction open; each defence must hold on its own.
//
// What: Db.Harden alone refuses ATTACH, VACUUM and VACUUM INTO through plain
// Exec; Db.PrepareStrict alone (on a connection not hardened) accepts one
// statement with trailing whitespace, comments and `;`, and refuses a second
// statement, trailing junk, transaction control, ATTACH and settings
// PRAGMAs while it keeps introspection and argument-free reads; trusted SQL
// prepared after it is unaffected; Db.IsAutocommit tracks BEGIN and COMMIT;
// and a hardened WalPool refuses ATTACH on its writer and readers.
//
// How: in-memory databases (ATTACH ':memory:' creates no file) and one
// file-backed hardened pool, through the kit.

const StrictOk: i32 = 0
const StrictMisuse: i32 = -1
const StrictUnknown: i32 = -2
// sqlite3.h primary result codes the checks expect.
const SqliteErrorCode: i32 = 1
const SqliteAuthCode: i32 = 23
// An extended result code's low byte is its primary code.
const SqlitePrimaryMask: i32 = 0xFF

// StrictCode returns StrictOk when PrepareStrict compiles sql (the statement
// is closed), StrictMisuse for Misuse, else sqlite's code.
StrictCode(d: &Db, sys: &System, sql: str): i32 {
    st := d.PrepareStrict(sys.arena, sys.io, sql) else e {
        if IsMisuse(e) {
            return StrictMisuse
        }
        return ErrorCode(e) else { StrictUnknown }
    }
    st.Close()
    return StrictOk
}

// ExecCode returns StrictOk when Exec runs sql, else sqlite's primary code.
ExecCode(d: &Db, sys: &System, sql: str): i32 {
    d.Exec(sys.io, sql) else e {
        c := ErrorCode(e) else return StrictUnknown
        return c & SqlitePrimaryMask
    }
    return StrictOk
}

test "kit Db.Harden alone refuses ATTACH, VACUUM and VACUUM INTO through plain Exec" (sys: &System) {
    open := Open(sys.arena, sys.io, ":memory:").Must()
    defer open.Close()
    Assert(ExecCode(&open, sys, "ATTACH ':memory:' AS spare") == StrictOk)
    Assert(ExecCode(&open, sys, "DETACH spare") == StrictOk)

    d := Open(sys.arena, sys.io, ":memory:").Must()
    defer d.Close()
    d.Exec(sys.io, "CREATE TABLE t(x)").Must()
    d.Harden(sys.io).Must()
    Assert(ExecCode(&d, sys, "ATTACH ':memory:' AS spare") == SqliteErrorCode)
    Assert(ExecCode(&d, sys, "VACUUM") == SqliteErrorCode)
    Assert(ExecCode(&d, sys, "VACUUM INTO ':memory:'") == SqliteErrorCode)
    // Defensive mode: SQL cannot open the schema for writing.
    Assert(ExecCode(
        &d,
        sys,
        "PRAGMA writable_schema=ON; UPDATE sqlite_schema SET sql = 'x'",
    ) != StrictOk)
    // Ordinary work goes on.
    Assert(ExecCode(&d, sys, "INSERT INTO t VALUES (1)") == StrictOk)
}

test "kit Db.PrepareStrict alone takes exactly one statement and refuses transaction control, ATTACH and settings PRAGMAs" (sys: &System) {
    d := Open(sys.arena, sys.io, ":memory:").Must()
    defer d.Close()
    d.Exec(sys.io, "CREATE TABLE t(id INTEGER PRIMARY KEY, name TEXT)").Must()

    Assert(StrictCode(&d, sys, "SELECT 1") == StrictOk)
    Assert(StrictCode(&d, sys, "SELECT 1;") == StrictOk)
    Assert(StrictCode(&d, sys, "SELECT 1; -- trailing\n /* block */ ;  ;\n") == StrictOk)
    Assert(StrictCode(&d, sys, "SELECT 1; SELECT 2") == StrictMisuse)
    Assert(StrictCode(&d, sys, "UPDATE t SET name = 'x'; DELETE FROM t") == StrictMisuse)
    Assert(StrictCode(&d, sys, "SELECT 1; garbage(") == StrictMisuse)
    Assert(StrictCode(&d, sys, "") == StrictMisuse)
    Assert(StrictCode(&d, sys, "-- only a comment") == StrictMisuse)

    Assert(StrictCode(&d, sys, "BEGIN") == SqliteAuthCode)
    Assert(StrictCode(&d, sys, "BEGIN IMMEDIATE") == SqliteAuthCode)
    Assert(StrictCode(&d, sys, "COMMIT") == SqliteAuthCode)
    Assert(StrictCode(&d, sys, "ROLLBACK") == SqliteAuthCode)
    Assert(StrictCode(&d, sys, "SAVEPOINT s") == SqliteAuthCode)
    Assert(StrictCode(&d, sys, "RELEASE s") == SqliteAuthCode)
    Assert(StrictCode(&d, sys, "ATTACH ':memory:' AS spare") == SqliteAuthCode)
    Assert(StrictCode(&d, sys, "DETACH spare") == SqliteAuthCode)
    Assert(StrictCode(&d, sys, "SELECT 1; BEGIN") == StrictMisuse)

    Assert(StrictCode(&d, sys, "PRAGMA query_only=OFF") == SqliteAuthCode)
    Assert(StrictCode(&d, sys, "PRAGMA journal_mode=DELETE") == SqliteAuthCode)
    Assert(StrictCode(&d, sys, "PRAGMA user_version = 7") == SqliteAuthCode)
    Assert(StrictCode(&d, sys, "PRAGMA writable_schema=ON") == SqliteAuthCode)
    Assert(StrictCode(&d, sys, "PRAGMA temp_store_directory = '.'") == SqliteAuthCode)
    Assert(StrictCode(&d, sys, "PRAGMA table_info(t)") == StrictOk)
    Assert(StrictCode(&d, sys, "PRAGMA main.TABLE_INFO(t)") == StrictOk)
    Assert(StrictCode(&d, sys, "PRAGMA User_Version") == StrictOk)
    Assert(StrictCode(&d, sys, "PRAGMA journal_mode") == StrictOk)

    // The authorizer lives for PrepareStrict's compile only: trusted SQL is unaffected.
    Assert(ExecCode(&d, sys, "PRAGMA user_version = 7") == StrictOk)
    d.Begin(sys.io).Must()
    d.Rollback(sys.io).Must()
}

test "kit Db.IsAutocommit tracks BEGIN, COMMIT and ROLLBACK" (sys: &System) {
    d := Open(sys.arena, sys.io, ":memory:").Must()
    defer d.Close()
    Assert(d.IsAutocommit())
    d.Begin(sys.io).Must()
    Assert(!d.IsAutocommit())
    d.Commit(sys.io).Must()
    Assert(d.IsAutocommit())
    d.Exec(sys.io, "SAVEPOINT s").Must()
    Assert(!d.IsAutocommit())
    d.Rollback(sys.io).Must()
    Assert(d.IsAutocommit())
}

test "kit hardened WalPool refuses ATTACH on its writer and readers" (sys: &System) {
    path := GuardPath(sys, "kit_hardened")
    RemoveGuardFiles(sys, path)
    defer RemoveGuardFiles(sys, path)
    var opts := DefaultWalOptions
    opts.readers = 2
    opts.hardened = true
    pool := OpenWalPool(sys.heap, sys.arena, sys.io, path, &opts).Must()
    defer pool.Close()
    w := pool.Writer(sys.io).Must()
    w.Db().Exec(sys.io, "CREATE TABLE t(id INTEGER PRIMARY KEY)").Must()
    attach_w := ExecCode(w.Db(), sys, "ATTACH ':memory:' AS spare")
    w.Release()
    r := pool.Reader(sys.io).Must()
    attach_r := ExecCode(r.Db(), sys, "ATTACH ':memory:' AS spare")
    r.Release()
    Assert(attach_w == SqliteErrorCode)
    Assert(attach_r == SqliteErrorCode)
}
