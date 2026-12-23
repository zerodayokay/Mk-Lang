// Why: SQLite answers PRAGMA journal_mode = WAL with the mode it kept when it
// cannot switch, and drops a synchronous or foreign_keys setting it does not
// take without an error. A program that promises durability must read back what
// is in force.
//
// What: Db.Settings and its Settings, JournalMode and SyncLevel.
//
// How: one job reads the five PRAGMAs under one hold of the connection lock, so
// no other task changes one in between.

import c.sqlite3
import std.raw
import std.runtime

// The statements of SettingsJob, each with one row of one column.
const SettingQueries: [5]str = [
    "PRAGMA main.journal_mode",
    "PRAGMA main.synchronous",
    "PRAGMA foreign_keys",
    "PRAGMA main.application_id",
    "PRAGMA main.user_version",
]

/// How a database keeps the old content of a transaction (PRAGMA journal_mode).
export enum JournalMode {
    /// A rollback journal, deleted at each commit.
    Delete
    /// A rollback journal, cut to no bytes at each commit.
    Truncate
    /// A rollback journal whose header is cleared at each commit.
    Persist
    /// A rollback journal in memory. A process that ends in a commit can
    /// destroy the database.
    Memory
    /// A write-ahead log.
    Wal
    /// No journal: no rollback, and the same risk as Memory.
    Off
}

/// PRAGMA synchronous as Db.Settings reads it. SyncMode, which EnableWal sets,
/// has no Extra.
export enum SyncLevel {
    Off
    Normal
    Full
    /// Full, plus a flush of the directory after a journal is deleted, on a file
    /// layer that has one.
    Extra
}

/// The settings of a connection that decide what a commit keeps, with the two
/// numbers a program marks its files with.
export struct Settings {
    /// The journal mode of the main database.
    export journal: JournalMode
    /// The flush level of the main database.
    export sync: SyncLevel
    /// Whether this connection enforces foreign keys.
    export foreign_keys: bool
    /// The program's own file type (PRAGMA application_id), 0 when never set.
    export application_id: i32
    /// The program's own schema number (PRAGMA user_version), 0 when never set.
    export user_version: i32
}

struct SettingsJobArgs {
    io: Io
    h_addr: uint
    journal: JournalMode
    // The answers to SettingQueries. The first is text, which journal holds.
    values: [5]i64
    rc: i32
}

/// Reads the settings now in force. The first use of a connection opens the
/// file here. Fails with Canceled in a cancelled scope, Busy when another
/// connection keeps the file locked past the busy timeout, and with sqlite's
/// code otherwise. Five short statements under one lock.
export Db.Settings(&self, io: Io): Error!Settings {
    g := try self.Lock(io)
    args := SettingsJobArgs(
        io,
        h_addr: raw.Addr(self.h),
        journal: JournalMode.Delete,
        values: [0; 5],
        rc: 0,
    )
    res := runtime.Blocking(io, args, SettingsJob) else e {
        g.Unlock()
        fail e
    }
    g.Unlock()
    if res.rc != sqlite3.SqliteOk {
        fail Fail(res.rc)
    }
    return Settings(
        journal: res.journal,
        sync: match res.values[1] {
            0 { SyncLevel.Off }
            1 { SyncLevel.Normal }
            2 { SyncLevel.Full }
            _ { SyncLevel.Extra }
        },
        foreign_keys: res.values[2] != 0,
        application_id: Trunc[i32](res.values[3]),
        user_version: Trunc[i32](res.values[4]),
    )
}

SettingsJob(var args: SettingsJobArgs): SettingsJobArgs {
    slot := PushCallIo(args.io)
    unsafe "h_addr is an open sqlite3 handle under its connection lock; column text is read before the next step" {
        h := raw.FromAddr[sqlite3.Sqlite3](args.h_addr)
        for i in 0..SettingQueries.Len() {
            sql := SettingQueries[i]
            var s := raw.Null[sqlite3.Sqlite3Stmt]()
            args.rc = sqlite3.sqlite3_prepare_v2(
                h,
                raw.StrData(sql),
                Trunc[i32](sql.Len()),
                raw.OfMut(mut s),
                raw.Null[*u8](),
            )
            if args.rc == sqlite3.SqliteOk {
                args.rc = sqlite3.sqlite3_step(s)
            }
            if args.rc == sqlite3.SqliteRow {
                args.rc = sqlite3.SqliteOk
                if i == 0 {
                    p := sqlite3.sqlite3_column_text(s, 0)
                    if raw.IsNull(p) {
                        args.rc = CodeNoMem
                    } else {
                        args.journal = JournalNamed(CStr(p) else { "" })
                    }
                } else {
                    args.values[i] = sqlite3.sqlite3_column_int64(s, 0)
                }
            } else {
                args.rc = sqlite3.sqlite3_extended_errcode(h)
            }
            _ = sqlite3.sqlite3_finalize(s)
            if args.rc != sqlite3.SqliteOk {
                break
            }
        }
    }
    PopCallIo(slot)
    return args
}

// JournalNamed is the mode SQLite names name.
JournalNamed(name: str): JournalMode {
    return match name {
        "truncate" { JournalMode.Truncate }
        "persist" { JournalMode.Persist }
        "memory" { JournalMode.Memory }
        "wal" { JournalMode.Wal }
        "off" { JournalMode.Off }
        _ { JournalMode.Delete }
    }
}
