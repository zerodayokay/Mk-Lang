// Why: Db.Begin and Db.Commit leave the open transaction to the caller's
// memory. An early return after Begin keeps the write lock, and nothing in the
// types says who ends a transaction whose COMMIT failed, or what that COMMIT
// left behind.
//
// What: Db.BeginTx, TxKind, TxState and the linear Tx: Commit, Rollback,
// Abandon, State and IsOpen. StepOnce, through which every statement runs, and
// the record of transactions it keeps in the Db.
//
// How: a Tx borrows its Db, so the connection cannot close under it. Commit and
// Rollback take the Tx only when they succeed. A failure therefore leaves it
// with the caller, who asks State what became of the transaction.
//
// Any statement may end a transaction, and any task may begin the next one on
// the same Db. So StepOnce compares SQLite's autocommit flag before and after
// each step: a step that turns it off began a transaction, which gets the next
// serial number. A Tx holds its number and touches no other transaction. The
// check and the statement run under one hold of the connection lock.

import c.sqlite3
import std.raw

/// How BeginTx takes the file's locks.
export enum TxKind {
    /// No lock until the first statement needs one. A later write fails with
    /// Busy when another connection wrote in between.
    Deferred
    /// The write lock at once, so no later statement waits for it.
    Immediate
    /// The write lock, and outside WAL mode no other reader either.
    Exclusive
}

/// What has become of a transaction (Tx.State).
export enum TxState {
    /// Still open. Nothing of it is committed.
    Open
    /// Ended by a COMMIT that succeeded, such as one run as text on the Db.
    Committed
    /// Ended, and nothing of it is in the database. A transaction that wrote
    /// nothing also reads so after a COMMIT run as text. SQLite needs a journal
    /// for this: with journal_mode Off it cannot roll back, and with Memory not on
    /// a disk that refuses the rollback's writes, so changes may remain then.
    NotCommitted
    /// Ended by an error after its COMMIT had begun to change files. All of it,
    /// a part (one of several attached databases) or nothing may be in the
    /// database: read the data to find out. In WAL mode, a crash before the next
    /// commit can still bring back a change that is not there now.
    Unknown
}

// A TxState as two bits of Db.tx_ends.
const TxOpenBits: u64 = 0
const TxCommittedBits: u64 = 1
const TxNotCommittedBits: u64 = 2
const TxUnknownBits: u64 = 3
const TxBits: u64 = 2
const TxMask: u64 = 3

// TxKept is how many transactions' ends Db.tx_ends holds.
const TxKept: u64 = 32

// AnyTx makes ExecCached run its statement whatever transaction is open. Serial
// numbers start at 1.
const AnyTx: u64 = 0

// The first index of an attached database; 0 is main and 1 the temporary one.
const TempDb: i32 = 1

/// An open transaction of a connection. It is linear: end it with Commit,
/// Rollback or Abandon. Run statements on the Db itself. Everything that uses
/// the Db meanwhile, from any task, is part of the transaction. A Tx never
/// touches a transaction that began on the Db after its own had ended.
export linear view struct Tx {
    db: &Db
    serial: u64
}

/// Begins a transaction. Fails with Busy when Immediate or Exclusive cannot take
/// its lock within the busy timeout, Sqlite(1) when the connection already has a
/// transaction open, and otherwise as Exec does, except that neither Interrupt
/// nor a limit stops it. On failure no transaction was begun. A cancel does not
/// cut a wait for a lock that has begun.
export Db.BeginTx(&self, io: Io, kind: TxKind): Error!Tx from self {
    serial := try self.ExecCached(
        io,
        match kind {
            .Deferred { "BEGIN" }
            .Immediate { "BEGIN IMMEDIATE" }
            .Exclusive { "BEGIN EXCLUSIVE" }
        },
        AnyTx,
    )
    return Tx(db: self, serial)
}

/// Commits and ends the Tx. On failure the caller still owns the Tx, and State
/// says what became of the transaction:
///
/// - Open after Canceled, a deferred foreign key violation (Sqlite(787)) and
///   Busy. Commit may be called again. Busy means that another connection keeps
///   a lock past the busy timeout, or that a statement of this Db that writes
///   has not run to its end, such as an INSERT with RETURNING. Waiting does not
///   help then: step that statement to its end, or reset it.
/// - NotCommitted after a full disk (Sqlite(13)) when one database was written
///   and its journal mode is neither Off nor Memory.
/// - Unknown after any other error of the disk, and after a full disk under
///   std.sim.
///
/// Fails with Sqlite(1), and does nothing, when the transaction had already
/// ended. Neither Db.Interrupt nor a limit stops a commit, and a cancel only
/// before it has begun.
export Tx.Commit(self, io: Io): Error!void {
    _ = try self.db.ExecCached(io, "COMMIT", self.serial)
    Tx(..) := self
}

/// Rolls back and ends the Tx. After it succeeds, nothing of the transaction is
/// in the database (but see TxState.NotCommitted for journal_mode Off). That
/// includes a transaction that SQLite had already rolled back. Fails with Sqlite(1) when the transaction has ended as Committed or
/// Unknown. On failure the caller still owns the Tx; Abandon ends it.
export Tx.Rollback(self, io: Io): Error!void {
    _ = self.db.ExecCached(io, "ROLLBACK", self.serial) else e {
        if self.State() != TxState.NotCommitted {
            fail e
        }
        AnyTx
    }
    Tx(..) := self
}

/// Rolls back and ends the Tx on an error path (`onerr tx.Abandon()`), through
/// the Db's own Io with cancellation masked. Does nothing to the database when
/// the transaction had already ended. Never fails: closing the Db ends a
/// transaction that would not roll back.
export Tx.Abandon(self) {
    _ = self.db.ExecCached(self.db.io.NoCancel(), "ROLLBACK", self.serial) else { AnyTx }
    Tx(..) := self
}

/// What has become of the transaction. The Db remembers its last 32: an older
/// one reads as Unknown. Waits for a statement that another task is running on
/// the Db. O(1) after that.
export Tx.State(&self): TxState {
    g := self.db.Hold(self.db.io)
    bits := TxStateOf(raw.Of(self.db), self.serial)
    g.Unlock()
    return match bits {
        TxOpenBits { TxState.Open }
        TxCommittedBits { TxState.Committed }
        TxNotCommittedBits { TxState.NotCommitted }
        _ { TxState.Unknown }
    }
}

/// Whether the transaction is still open. A COMMIT or ROLLBACK run as text ends
/// it. So can a statement that fails: on a full disk, an I/O error or lack of
/// memory, when Interrupted while it wrote, and on a conflict that asks for it
/// (INSERT OR ROLLBACK, ON CONFLICT ROLLBACK, RAISE(ROLLBACK)). What runs on the
/// Db after that commits statement by statement. Same cost as State.
export Tx.IsOpen(&self): bool {
    return self.State() == TxState.Open
}

// StepOnce is sqlite3_step(s) for a statement of db, under its connection lock.
// It names s to the progress handler (watch.mk) and records a transaction that
// the step began or ended.
StepOnce(db: *Db, s: *sqlite3.Sqlite3Stmt): i32 {
    unsafe "db is live, its connection lock is held and s is a statement of it" {
        w := (*db).watch
        was_auto := sqlite3.sqlite3_get_autocommit((*db).h) != 0
        if was_auto {
            TxSettle(db)
        }
        (*w).stmt = s
        (*w).committing = 0
        rc := sqlite3.sqlite3_step(s)
        (*w).stmt = raw.Null[sqlite3.Sqlite3Stmt]()
        is_auto := sqlite3.sqlite3_get_autocommit((*db).h) != 0
        ok := rc == sqlite3.SqliteDone || rc == sqlite3.SqliteRow
        if was_auto && !is_auto {
            (*db).tx_count += 1
            (*db).tx_ends = (*db).tx_ends << TxBits
            // Lack of memory can be reported by a BEGIN that took effect.
            return if ok { rc } else { sqlite3.SqliteDone }
        }
        if !was_auto && is_auto {
            (*db).tx_ends = (*db).tx_ends | (if (*w).committing == 0 {
                TxNotCommittedBits
            } else if ok {
                TxCommittedBits
            } else if (*w).committing == 1 && rc & PrimaryMask == CodeFull {
                TxNotCommittedBits
            } else {
                TxUnknownBits
            })
        }
        return rc
    }
}

// TxSettle records the end of a transaction that did not end in a step: SQLite
// rolls back when the reset of a half-run statement fails. db's connection lock
// is held and SQLite is in autocommit mode.
TxSettle(db: *Db) {
    unsafe "db is live and its connection lock is held" {
        if (*db).tx_count > 0 && (*db).tx_ends & TxMask == TxOpenBits {
            (*db).tx_ends = (*db).tx_ends | TxNotCommittedBits
        }
    }
}

// TxStateOf is the state of db's transaction numbered serial, as the two bits of
// Db.tx_ends. db's connection lock is held.
TxStateOf(db: *Db, serial: u64): u64 {
    unsafe "db is live and its connection lock is held" {
        if sqlite3.sqlite3_get_autocommit((*db).h) != 0 {
            TxSettle(db)
        }
        age := (*db).tx_count - serial
        if age >= TxKept {
            return TxUnknownBits
        }
        return ((*db).tx_ends >> (TxBits * age)) & TxMask
    }
}

// WatchCommit is the connection's commit hook. SQLite calls it when a commit has
// every lock it needs and is about to change files. It counts the databases that
// the commit writes in Watch.committing. Only a single one that Restorable
// accepts is certain to be unchanged after a full disk, so any other one counts
// twice. The answer 0 lets the commit go on.
WatchCommit(user: *void): i32 {
    unsafe "user is the connection's Watch, and the calls only read the connection that is committing on this thread" {
        w := raw.PtrCast[void, Watch](user)
        var i: i32 = 0
        for {
            name := sqlite3.sqlite3_db_name((*w).h, i)
            if raw.IsNull(name) {
                break
            }
            if i != TempDb && sqlite3.sqlite3_txn_state((*w).h, name) == sqlite3.SqliteTxnWrite {
                (*w).committing += if Restorable((*w).h, name) { 1 } else { 2 }
            }
            i += 1
        }
        // Only the temporary database: nothing outlives the connection.
        if (*w).committing == 0 {
            (*w).committing = 1
        }
    }
    return 0
}

// Restorable reports whether a commit to h's database name leaves nothing of
// itself behind when the disk is full. It needs a rollback journal or a
// write-ahead log in a file. A rollback from a journal in memory writes the old
// pages back, for which the disk is full too, and leaves nothing to repeat it
// from. Such a journal has no x_device_characteristics. It also needs a file layer that promises power-safe
// overwrites, which std.sim's does not: without the promise SQLite repeats the
// log frame that ends a commit, and the disk may be full at the repeat.
Restorable(h: *sqlite3.Sqlite3, name: *u8): bool {
    log := FileOf(h, name, sqlite3.SqliteFcntlJournalPointer)
    file := FileOf(h, name, sqlite3.SqliteFcntlFilePointer)
    unsafe "SQLite's files live as long as the database, and one with methods is open" {
        if raw.IsNull(log) || raw.IsNull((*log).p_methods) || raw.IsNull(file) || raw.IsNull((*file).p_methods) {
            return false
        }
        _ = (*(*log).p_methods).x_device_characteristics else return false
        ask := (*(*file).p_methods).x_device_characteristics else return false
        return ask(file) & IocapPowersafeOverwrite != 0
    }
}

// FileOf is the file that sqlite3_file_control gives for op, null without one.
FileOf(h: *sqlite3.Sqlite3, name: *u8, op: i32): *sqlite3.Sqlite3File {
    var file := raw.Null[sqlite3.Sqlite3File]()
    unsafe "h is open on this thread, and op writes one pointer to file" {
        _ = sqlite3.sqlite3_file_control(
            h,
            name,
            op,
            raw.PtrCast[*sqlite3.Sqlite3File, void](raw.OfMut(mut file)),
        )
    }
    return file
}
