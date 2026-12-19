// Why: expose std.db.sqlite's full concurrent WAL, value-type, metadata, and
// deterministic std.sim VFS surface through a zero-unsafe kit so consumer
// packages stay free of C sources, C imports, and unsafe modules.
//
// What: re-exports of every public type, error, constant, and entry point from
// std.db.sqlite (Db, Stmt, WalPool, WalConn, WalOptions, DefaultWalOptions,
// SyncMode, ValueKind, Error, Sqlite, Busy, Misuse, Interrupted, Initialize, Open, OpenReadOnly,
// OpenWalPool).
//
// How: pure type aliases and thin forwarding wrappers over std.db.sqlite, with
// zero unsafe blocks.

import db = std.db.sqlite

/// An open SQLite connection (linear; end with Close).
export type Db = db.Db

/// One prepared statement borrowing its Db and arena (linear; end with Close).
export type Stmt = db.Stmt

/// A concurrent WAL pool owning one writer and N concurrent read-only readers.
export type WalPool = db.WalPool

/// A leased connection from a WalPool (linear; return with Release).
export type WalConn = db.WalConn

/// Configuration for WalPool.Open / OpenWalPool.
export type WalOptions = db.WalOptions

/// SQLite's five dynamic storage classes returned by Stmt.ColumnType.
export type ValueKind = db.ValueKind

/// One column of a row as Stmt.ReadRow copies it.
export type ColumnValue = db.ColumnValue

/// What Stmt.StepRow found: done, a row read, or a row past the caller's bound.
export type RowStep = db.RowStep

/// Durability level for Db.EnableWal and WalOptions.sync.
export type SyncMode = db.SyncMode

/// A sqlite failure carrying SQLite's extended result code.
export type Sqlite = db.Sqlite

/// SQLITE_BUSY: another connection holds a lock past the busy timeout.
export type Busy = db.Busy

/// SQLITE_MISUSE: invalid interface use, empty Prepare, or in-memory WalPool.
export type Misuse = db.Misuse

/// A step limit, time limit or explicit interrupt stopped the query.
export type Interrupted = db.Interrupted

/// Every failure of SQLite operations.
export type Error = db.Error

/// Default WalPool configuration (4 readers, Normal sync, 5000 ms busy timeout,
/// foreign_keys enabled).
export const DefaultWalOptions: WalOptions = db.DefaultWalOptions

/// Install Mk's SQLite callbacks before any foreign extension initializes
/// the library. Open already does this. The first result is shared across
/// the process, including failures. O(1) after initialization.
export Initialize(): Error!void {
    try db.Initialize()
}

/// Opens the database file at path for reading and writing, creating it when
/// missing; "" or ":memory:" opens an in-memory database.
export Open(a: &Arena, io: Io, path: str): Error!Db {
    return try db.Open(a, io, path)
}

/// Opens the existing database file at path for reading only: no statement on
/// the connection can write it (SQLITE_OPEN_READONLY).
export OpenReadOnly(a: &Arena, io: Io, path: str): Error!Db {
    return try db.OpenReadOnly(a, io, path)
}

/// Opens a concurrent WAL pool with one writer and o.readers read-only readers.
export OpenWalPool(h: &Heap, a: &Arena, io: Io, path: str, o: &WalOptions): Error!WalPool from h {
    return try db.WalPool.Open(h, a, io, path, o)
}

/// Returns SQLite's extended result code when e is a Sqlite(code) error, else none.
export ErrorCode(e: Error): ?i32 {
    return match e {
        db.Sqlite(code) { some(code) }
        _ { none }
    }
}

/// Reports whether e is Busy (SQLITE_BUSY).
export IsBusy(e: Error): bool {
    return match e {
        db.Busy { true }
        _ { false }
    }
}

/// Reports whether e is Misuse (SQLITE_MISUSE or invalid WalPool path).
export IsMisuse(e: Error): bool {
    return match e {
        db.Misuse { true }
        _ { false }
    }
}

/// Reports whether e is OutOfMemory.
export IsOutOfMemory(e: Error): bool {
    return match e {
        OutOfMemory { true }
        _ { false }
    }
}

/// Reports whether e is Canceled.
export IsCanceled(e: Error): bool {
    return match e {
        Canceled { true }
        _ { false }
    }
}

/// Report a connection interruption separately from task cancellation.
export IsInterrupted(e: Error): bool {
    return match e {
        db.Interrupted { true }
        _ { false }
    }
}
