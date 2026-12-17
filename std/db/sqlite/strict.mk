// Why: a program that runs SQL text it did not write (from a plugin, a script
// or a tenant) must not let that text reach outside the database file, flip
// the connection's settings, run more statements than it was handed, or leave
// a transaction open on a shared connection for the next caller's writes.
//
// What: Db.Harden (SQLITE_DBCONFIG_DEFENSIVE and no attached databases),
// Db.PrepareStrict (exactly one statement, compiled under an authorizer that
// denies ATTACH, DETACH, transaction control and settings PRAGMAs),
// Db.IsAutocommit, and Db.RollbackOpen, which WalConn.Release runs for a
// transaction its holder left open.
//
// How: the first strict compile on a connection installs the authorizer once,
// with a gate word (StrictGate) as its user data; installing an authorizer
// expires every statement the connection has compiled, so it is never set
// again. The authorizer checks only while the gate is armed, which
// PrepareStrict does for its own compile only, under the connection lock, and
// undoes before the lock is released: trusted SQL on the same connection, and
// SQLite's recompile of a kept statement whose schema changed, never meet it.
// PrepareStrict then compiles the text after the first statement the same way
// and fails unless that text holds nothing but whitespace, comments and empty
// statements. SQLite has no authorizer action for VACUUM; VACUUM and VACUUM
// INTO attach a database, which a hardened connection refuses.

import c.sqlite3
import std.raw
import std.rt
import std.runtime

// sqlite3_db_config switches take 1 to enable; sqlite3_limit takes the new
// limit (sqlite3.h).
const DbConfigOn: i32 = 1
const NoAttachedDatabases: i32 = 0
// StrictGate.armed values.
const StrictDisarmed: u64 = 0
const StrictArmed: u64 = 1
// ASCII case folding for PRAGMA names.
const AsciiUpperA: u8 = 0x41
const AsciiUpperZ: u8 = 0x5A
const AsciiCaseBit: u8 = 0x20

// PRAGMAs that only read, whatever argument they take: schema introspection
// by table or index name.
const IntrospectPragmas: [7]str = [
    "table_info",
    "table_xinfo",
    "table_list",
    "index_info",
    "index_xinfo",
    "index_list",
    "foreign_key_list",
]

// PRAGMAs that only read when given no argument (with one, most set a value).
const ReadPragmas: [16]str = [
    "application_id",
    "collation_list",
    "compile_options",
    "data_version",
    "database_list",
    "encoding",
    "foreign_keys",
    "freelist_count",
    "function_list",
    "journal_mode",
    "module_list",
    "page_count",
    "page_size",
    "pragma_list",
    "schema_version",
    "user_version",
]

/// The user data of a connection's StrictAuthorizer: armed only while a strict
/// compile runs. Allocated by the connection's first strict compile, freed by
/// Db.Close after the connection is closed.
struct StrictGate {
    armed: raw.Atomic[u64]
}

// StrictGateEnsure is the address of db's StrictGate, allocated and installed
// with StrictAuthorizer (disarmed) on first use; 0 when memory runs out. The
// caller holds db's connection lock.
StrictGateEnsure(db: *Db): uint {
    unsafe "db is live and its connection lock is held, so its gate is this caller's alone" {
        if !raw.IsNull((*db).strict) {
            return raw.Addr((*db).strict)
        }
        p := rt.HeapAlloc(SizeOf[StrictGate](), AlignOf[StrictGate]())
        if raw.IsNull(p) {
            return 0
        }
        gate := raw.PtrCast[u8, StrictGate](p)
        raw.Write(gate, StrictGate(armed: raw.Atomic[u64].New(StrictDisarmed)))
        _ = sqlite3.sqlite3_set_authorizer(
            (*db).h,
            some(StrictAuthorizer),
            raw.PtrCast[StrictGate, void](gate),
        )
        (*db).strict = gate
        return raw.Addr(gate)
    }
}

// StrictGateFree frees db's StrictGate, if any; the caller has closed db's
// connection and holds its lock.
StrictGateFree(db: *Db) {
    unsafe "db's connection is closed, so nothing reads its gate" {
        g := (*db).strict
        if raw.IsNull(g) {
            return
        }
        rt.HeapFree(raw.PtrCast[StrictGate, u8](g), SizeOf[StrictGate](), AlignOf[StrictGate]())
        (*db).strict = raw.Null[StrictGate]()
    }
}

/// Hardens the connection for SQL from callers outside the program's trust:
/// turns on SQLITE_DBCONFIG_DEFENSIVE (no writable_schema, no direct writes
/// to shadow tables, no corruption of the file by SQL) and allows no
/// attached database (SQLITE_LIMIT_ATTACHED 0), so ATTACH, VACUUM and VACUUM
/// INTO fail with Sqlite(1). SQL cannot undo either setting. Fails with
/// Canceled in a cancelled scope, or with sqlite's code. O(1).
export Db.Harden(&self, io: Io): Error!void {
    g := try self.Lock(io)
    var rc: i32 = 0
    unsafe "self.h is open and under the connection lock" {
        rc = sqlite3.sqlite3_db_config(
            self.h,
            sqlite3.SqliteDbconfigDefensive,
            DbConfigOn,
            raw.Null[i32](),
        )
        if rc == sqlite3.SqliteOk {
            _ = sqlite3.sqlite3_limit(self.h, sqlite3.SqliteLimitAttached, NoAttachedDatabases)
        }
    }
    g.Unlock()
    if rc != sqlite3.SqliteOk {
        fail Fail(rc)
    }
}

/// Whether the connection is in autocommit mode: no BEGIN or SAVEPOINT has
/// left a transaction open (sqlite3_get_autocommit). O(1).
export Db.IsAutocommit(&self): bool {
    g := self.Hold(self.io)
    var on := true
    unsafe "self.h is open and under the connection lock" {
        on = sqlite3.sqlite3_get_autocommit(self.h) != 0
    }
    g.Unlock()
    return on
}

/// Rolls back a transaction left open on the connection (BEGIN or SAVEPOINT
/// without COMMIT or ROLLBACK), through the connection's open Io with
/// cancellation masked, so its next user starts in autocommit mode; does
/// nothing in autocommit mode. Cannot fail: a ROLLBACK that fails leaves the
/// transaction open, as IsAutocommit then reports.
export Db.RollbackOpen(&self) {
    if self.IsAutocommit() {
        return
    }
    self.Exec(self.io.NoCancel(), "ROLLBACK") else {}
}

/// Compiles sql, which must hold exactly one statement, for a caller outside
/// the program's trust. Fails with Misuse when sql holds no statement or
/// anything but whitespace, comments and `;` after its first one, and with
/// Sqlite(23) (SQLITE_AUTH) when the statement is ATTACH, DETACH, BEGIN,
/// COMMIT, ROLLBACK, SAVEPOINT, RELEASE, or a PRAGMA other than schema
/// introspection (table_info, index_list, ...) or a read of a setting with
/// no argument (user_version, journal_mode, ...). Otherwise fails as Prepare
/// does. The check holds at compile time only: for VACUUM and VACUUM INTO,
/// which no authorizer sees, Harden the connection. O(len(sql)).
export Db.PrepareStrict(&self, a: &Arena, io: Io, sql: str): Error!Stmt from self, a {
    if sql.Len() > MaxSqlBytes {
        fail Sqlite(code: CodeTooBig)
    }
    g := try self.Lock(io)
    gate_addr := StrictGateEnsure(raw.Of(self))
    if gate_addr == 0 {
        g.Unlock()
        fail Fail(CodeNoMem)
    }
    var sql_addr: uint = 0
    unsafe "sql bytes stay live in PrepareStrict's frame until Blocking returns" {
        sql_addr = raw.Addr(raw.StrData(sql))
    }
    args := PrepareJobArgs(
        io,
        h_addr: raw.Addr(self.h),
        sql_addr,
        sql_len: Trunc[i32](sql.Len()),
        gate_addr,
        ..zero
    )
    res := runtime.Blocking(io, args, StrictPrepareJob) else e {
        g.Unlock()
        fail e
    }
    g.Unlock()
    if res.rc != sqlite3.SqliteOk {
        fail Fail(res.rc)
    }
    if res.stmt_addr == 0 {
        fail Misuse
    }
    unsafe "res.stmt_addr is a live sqlite3_stmt prepared by StrictPrepareJob" {
        return Stmt(
            s: raw.FromAddr[sqlite3.Sqlite3Stmt](res.stmt_addr),
            db: raw.Of(self),
            io,
            cached: 0,
        )
    }
}

// StrictPrepareJob compiles the first statement with the connection's
// StrictAuthorizer armed, then compiles the rest of the text the same way and
// fails with CodeMisuse (the first statement finalized) if any of it is a
// statement; the authorizer is disarmed again before it returns.
StrictPrepareJob(var args: PrepareJobArgs): PrepareJobArgs {
    slot := PushCallIo(args.io)
    var s := raw.Null[sqlite3.Sqlite3Stmt]()
    var rc: i32 = 0
    unsafe "h_addr is an open sqlite3 handle under its connection lock, gate_addr its installed StrictGate; sql_addr holds sql_len bytes" {
        h := raw.FromAddr[sqlite3.Sqlite3](args.h_addr)
        gate := raw.FromAddr[StrictGate](args.gate_addr)
        base := raw.FromAddr[u8](args.sql_addr)
        total := int(args.sql_len)
        (*gate).armed.Store(StrictArmed)
        var tail := raw.Null[u8]()
        rc = sqlite3.sqlite3_prepare_v2(
            h,
            base,
            args.sql_len,
            raw.OfMut(mut s),
            raw.OfMut(mut tail),
        )
        if rc != sqlite3.SqliteOk {
            rc = sqlite3.sqlite3_extended_errcode(h)
        } else if !raw.IsNull(s) {
            var off := Trunc[int](raw.Addr(tail) - raw.Addr(base))
            for off < total {
                var extra := raw.Null[sqlite3.Sqlite3Stmt]()
                var next := raw.Null[u8]()
                trc := sqlite3.sqlite3_prepare_v2(
                    h,
                    raw.Offset(base, off),
                    Trunc[i32](total - off),
                    raw.OfMut(mut extra),
                    raw.OfMut(mut next),
                )
                if trc != sqlite3.SqliteOk || !raw.IsNull(extra) {
                    if !raw.IsNull(extra) {
                        _ = sqlite3.sqlite3_finalize(extra)
                    }
                    rc = CodeMisuse
                    break
                }
                next_off := Trunc[int](raw.Addr(next) - raw.Addr(base))
                if next_off <= off {
                    break
                }
                off = next_off
            }
            if rc != sqlite3.SqliteOk {
                _ = sqlite3.sqlite3_finalize(s)
                s = raw.Null[sqlite3.Sqlite3Stmt]()
            }
        }
        (*gate).armed.Store(StrictDisarmed)
    }
    PopCallIo(slot)
    args.stmt_addr = raw.Addr(s)
    args.rc = rc
    return args
}

// StrictAuthorizer is the sqlite3_set_authorizer callback of PrepareStrict,
// with the connection's StrictGate as user: while the gate is armed it denies
// ATTACH, DETACH, transaction control and every PRAGMA outside
// IntrospectPragmas and argument-free ReadPragmas; disarmed, it allows all.
StrictAuthorizer(user: *void, action: i32, arg1: *u8, arg2: *u8, db_name: *u8, trigger: *u8): i32 {
    _ = db_name
    _ = trigger
    var armed := false
    unsafe "user is the connection's StrictGate, freed only after the connection is closed" {
        armed = (*raw.PtrCast[void, StrictGate](user)).armed.Load() != StrictDisarmed
    }
    if !armed {
        return sqlite3.SqliteOk
    }
    if action == sqlite3.SqliteAttach || action == sqlite3.SqliteDetach {
        return sqlite3.SqliteDeny
    }
    if action == sqlite3.SqliteTransaction || action == sqlite3.SqliteSavepoint {
        return sqlite3.SqliteDeny
    }
    if action != sqlite3.SqlitePragma {
        return sqlite3.SqliteOk
    }
    if raw.IsNull(arg1) {
        return sqlite3.SqliteDeny
    }
    name := CStr(arg1) else return sqlite3.SqliteDeny
    if PragmaIn(name, &IntrospectPragmas) {
        return sqlite3.SqliteOk
    }
    if raw.IsNull(arg2) && PragmaIn(name, &ReadPragmas) {
        return sqlite3.SqliteOk
    }
    return sqlite3.SqliteDeny
}

// PragmaIn reports whether name is one of names, ignoring ASCII case.
PragmaIn(name: str, names: []str): bool {
    for n in names {
        if AsciiFoldEq(name, n) {
            return true
        }
    }
    return false
}

// AsciiFoldEq compares s with the lower-case ASCII word lower, ignoring the
// case of s.
AsciiFoldEq(s: str, lower: str): bool {
    sb := s.AsBytes()
    lb := lower.AsBytes()
    if sb.Len() != lb.Len() {
        return false
    }
    for i in 0..sb.Len() {
        var b := sb[i]
        if b >= AsciiUpperA && b <= AsciiUpperZ {
            b = b | AsciiCaseBit
        }
        if b != lb[i] {
            return false
        }
    }
    return true
}
