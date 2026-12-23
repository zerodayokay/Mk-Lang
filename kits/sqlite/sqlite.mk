// Why: expose std.db.sqlite's full concurrent WAL, value-type, metadata, and
// deterministic std.sim VFS surface through a zero-unsafe kit so consumer
// packages stay free of C sources, C imports, and unsafe modules.
//
// What: re-exports of every public type, error, constant, and entry point from
// std.db.sqlite: Db, Stmt, Tx, TxKind, TxState, WalPool, WalConn, WalOptions,
// DefaultWalOptions, BackupOptions, DefaultBackupOptions, Settings, JournalMode,
// SyncLevel, SyncMode, Access, ValueKind, ColumnValue, RowStep, Error, Sqlite,
// Busy, Misuse, Interrupted, WrongType, Initialize, Open, OpenReadOnly, OpenVfs
// and OpenWalPool.
//
// How: pure type aliases and thin forwarding wrappers over std.db.sqlite, with
// zero unsafe blocks.

import db = std.db.sqlite
import std.fs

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

/// An open transaction (linear; end with Commit, Rollback or Abandon).
export type Tx = db.Tx

/// How Db.BeginTx takes the file's locks.
export type TxKind = db.TxKind

/// What has become of a transaction: Open, Committed, NotCommitted or Unknown.
export type TxState = db.TxState

/// The settings Db.Settings reads back.
export type Settings = db.Settings

/// How a database keeps the old content of a transaction.
export type JournalMode = db.JournalMode

/// PRAGMA synchronous as Db.Settings reads it.
export type SyncLevel = db.SyncLevel

/// Limits of Db.BackupTo.
export type BackupOptions = db.BackupOptions

/// 256 pages a step and 16 restarts.
export const DefaultBackupOptions: BackupOptions = db.DefaultBackupOptions

/// What an Exact read reports for a NULL or another storage class.
export type WrongType = db.WrongType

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

/// Every failure of this kit: Error with what the Exact reads and Db.BackupTo
/// add. AsError and AsWrongType take it.
export type AnyError = db.Error | db.WrongType | Utf8Error | fs.Error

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

/// What OpenVfs may do with the database file.
export type Access = db.Access

/// Opens the database at path through the SQLite VFS registered under the name
/// vfs. A layer other than Open's works outside io, so it takes a native Io.
/// Fails with Misuse for any other Io and for a name that is not registered.
export OpenVfs(a: &Arena, io: Io, path: str, access: Access, vfs: str): Error!Db {
    return try db.OpenVfs(a, io, path, access, vfs)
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

/// Returns e as an Error, for the helpers here, or none when it is what only the
/// Exact reads or Db.BackupTo fail with.
export AsError(e: AnyError): ?Error {
    return match e {
        db.Sqlite(code) { some(db.Sqlite(code)) }
        db.Busy { some(db.Busy) }
        db.Misuse { some(db.Misuse) }
        db.Interrupted { some(db.Interrupted) }
        OutOfMemory { some(OutOfMemory) }
        Canceled { some(Canceled) }
        _ { none }
    }
}

/// Returns the column, the storage class an Exact read asked for and the one
/// it found when e is a WrongType, else none. A NULL is found as Null.
export AsWrongType(e: AnyError): ?(col: int, want: ValueKind, got: ValueKind) {
    return match e {
        db.WrongType(col, want, got) { some((col, want, got)) }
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
