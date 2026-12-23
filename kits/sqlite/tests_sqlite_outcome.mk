// Why: a program that is told the opposite of what its commit did loses a write
// or makes it twice, and a transaction's owner must never end another one.
//
// What: Tx.State after every way to end a transaction, an ended Tx beside every
// way to begin the next one, and what a limit, an Interrupt, a cancel and a full
// disk leave behind. The kit's helpers as function values.
//
// How: each check compares the answer of a call with the rows that are there
// afterwards.

import raw_db = std.db.sqlite
import std.atomic
import std.sim
import std.time

// End finishes the open transaction in the way numbered way, without its Tx, and
// returns the state its Tx must then have.
End(sys: &System, db: &Db, way: int): TxState {
    match way {
        0 { db.Commit(sys.io).Must() }
        1 { db.Exec(sys.io, "COMMIT").Must() }
        2 { Assert(Runs(sys, db, "COMMIT")) }
        3 { db.Rollback(sys.io).Must() }
        4 { db.Exec(sys.io, "ROLLBACK").Must() }
        5 { Assert(Runs(sys, db, "ROLLBACK")) }
        6 { db.RollbackOpen() }
        7 { Assert(!Runs(sys, db, "INSERT OR ROLLBACK INTO t VALUES (0)")) }
        _ { db.Exec(sys.io, "INSERT OR ROLLBACK INTO t VALUES (0)") else {} }
    }
    return if way < 3 { TxState.Committed } else { TxState.NotCommitted }
}

const EndWays: int = 9

// Runs steps sql as a prepared statement and reports whether it succeeded.
Runs(sys: &System, db: &Db, sql: str): bool {
    var q := db.Prepare(sys.arena, sys.io, sql).Must()
    defer q.Close()
    _ = q.Step(sys.io) else return false
    return true
}

// Start begins a transaction in the way numbered way, without a Tx.
Start(sys: &System, db: &Db, way: int) {
    match way {
        0 { db.Begin(sys.io).Must() }
        1 { db.BeginImmediate(sys.io).Must() }
        2 { db.Exec(sys.io, "BEGIN").Must() }
        3 { Assert(Runs(sys, db, "BEGIN EXCLUSIVE")) }
        _ { db.Exec(sys.io, "SAVEPOINT s").Must() }
    }
}

const StartWays: int = 5

// CheckEnded uses up a Tx whose transaction ended as want. No call of it may
// succeed in ending anything.
CheckEnded(io: Io, tx: Tx, want: TxState, abandon: bool) {
    Assert(tx.State() == want && !tx.IsOpen())
    if abandon {
        tx.Abandon()
        return
    }
    tx.Commit(io) else e {
        Assert(ErrorCode(e).Must() == 1)
        tx.Rollback(io) else denied {
            Assert(ErrorCode(denied).Must() == 1 && want == TxState.Committed)
            tx.Abandon()
            return
        }
        Assert(want == TxState.NotCommitted)
        return
    }
    Assert(false)
}

test "an ended Tx says how it ended and leaves the next transaction alone" (sys: &System) {
    db := Open(sys.arena, sys.io, ":memory:").Must()
    defer db.Close()
    db.Exec(sys.io, "CREATE TABLE t(x INTEGER PRIMARY KEY); INSERT INTO t VALUES (0)").Must()
    for abandon in [false, true] {
        for end in 0..EndWays {
            for start in 0..StartWays + 1 {
                before := Rows(sys.arena, sys.io, &db)
                first := db.BeginTx(sys.io, TxKind.Immediate).Must()
                db.Exec(sys.io, "INSERT INTO t(x) SELECT max(x) + 1 FROM t").Must()
                Assert(first.State() == TxState.Open)
                want := End(sys, &db, end)
                kept := before + (if want == TxState.Committed { 1 } else { 0 })
                if start == StartWays {
                    second := db.BeginTx(sys.io, TxKind.Deferred).Must()
                    db.Exec(sys.io, "INSERT INTO t(x) SELECT max(x) + 1 FROM t").Must()
                    CheckEnded(sys.io, first, want, abandon)
                    Assert(second.IsOpen())
                    second.Rollback(sys.io).Must()
                } else {
                    Start(sys, &db, start)
                    db.Exec(sys.io, "INSERT INTO t(x) SELECT max(x) + 1 FROM t").Must()
                    CheckEnded(sys.io, first, want, abandon)
                    Assert(!db.IsAutocommit())
                    db.Rollback(sys.io).Must()
                }
                Assert(Rows(sys.arena, sys.io, &db) == kept)
            }
        }
    }
}

test "a Tx remembers its end for 31 more transactions and is Unknown after that" (sys: &System) {
    db := Open(sys.arena, sys.io, ":memory:").Must()
    defer db.Close()
    db.Exec(sys.io, "CREATE TABLE t(x)").Must()
    tx := db.BeginTx(sys.io, TxKind.Immediate).Must()
    db.Exec(sys.io, "INSERT INTO t VALUES (1); COMMIT").Must()
    for _ in 0..31 {
        Assert(tx.State() == TxState.Committed)
        db.Exec(sys.io, "BEGIN; ROLLBACK").Must()
    }
    Assert(tx.State() == TxState.Committed)
    db.Exec(sys.io, "BEGIN").Must()
    Assert(tx.State() == TxState.Unknown)
    tx.Rollback(sys.io) else {
        tx.Abandon()
        Assert(!db.IsAutocommit())
        return
    }
    Assert(false)
}

// Trials is well above the 500 commits in which a limit of one instruction met
// the end of a commit once.
const Trials: int = 3000

// Tally counts what a run of Trials changes to table t was told.
struct Tally {
    made: i64
    stopped: i64
}

// Change adds one row to t in the way numbered way and reports whether it was
// told that the row is there. Only the way's own statement may be Interrupted.
Change(io: Io, db: &Db, keep: mut Stmt, commit: mut Stmt, way: int): bool {
    if way == 0 {
        // One autocommit statement, stepped again and again.
        defer keep.Reset()
        _ = keep.Step(io) else e {
            Assert(IsInterrupted(e))
            return false
        }
        return true
    }
    tx := db.BeginTx(io, TxKind.Immediate).Must()
    _ = keep.Step(io) else e {
        Assert(IsInterrupted(e))
        keep.Reset()
        tx.Rollback(io).Must()
        return false
    }
    keep.Reset()
    if way == 1 {
        tx.Commit(io).Must()
        return true
    }
    _ = commit.Step(io) else e {
        Assert(IsInterrupted(e) && tx.IsOpen())
        commit.Reset()
        tx.Rollback(io).Must()
        return false
    }
    commit.Reset()
    Assert(tx.State() == TxState.Committed)
    tx.Abandon()
    return true
}

// CheckChanges runs Trials changes in every way and compares the rows with what
// was told.
CheckChanges(a: &Arena, io: Io, db: &Db): Tally {
    var sum := Tally(made: 0, stopped: 0)
    var keep := db.Prepare(a, io, "INSERT INTO t VALUES (1)").Must()
    defer keep.Close()
    var commit := db.Prepare(a, io, "COMMIT").Must()
    defer commit.Close()
    for way in 0..3 {
        for _ in 0..Trials {
            if Change(io, db, mut keep, mut commit, way) {
                sum.made += 1
            } else {
                sum.stopped += 1
            }
        }
    }
    return sum
}

test "a limit never denies a change that was made" (sys: &System) {
    for steps in [true, false] {
        db := Open(sys.arena, sys.io, ":memory:").Must()
        defer db.Close()
        db.Exec(sys.io, "CREATE TABLE t(x)").Must()
        if steps {
            db.SetStepLimit(1)
        } else {
            db.SetTimeLimit(time.Nanos(1))
        }
        sum := CheckChanges(sys.arena, sys.io, &db)
        db.SetStepLimit(0)
        db.SetTimeLimit(time.Nanos(0))
        Assert(Rows(sys.arena, sys.io, &db) == sum.made)
    }
}

InterruptUntil(io: Io, db: &Db, done: &atomic.AtomicInt) {
    for done.Load() == 0 {
        db.Interrupt()
        // The only carrier may be this task's.
        io.Yield().Must()
    }
}

test "an Interrupt from another task never denies a change that was made" (sys: &System) {
    db := Open(sys.arena, sys.io, ":memory:").Must()
    defer db.Close()
    db.Exec(sys.io, "CREATE TABLE t(x)").Must()
    done := atomic.AtomicInt.New(0)
    var sum := Tally(made: 0, stopped: 0)
    scope s := sys.io.Scope() {
        s.go InterruptUntil(sys.io, &db, &done)
        sum = CheckChanges(sys.arena, sys.io, &db)
        done.Store(1)
    }
    Assert(Rows(sys.arena, sys.io, &db) == sum.made)
}

test "a deadline stops a commit before it begins or not at all" (sys: &System) {
    var sm := sim.Sim.New(sys.arena, 11).Must()
    defer sm.Free()
    io := sm.Io()
    a := sys.arena
    db := Open(a, io, "late.db").Must()
    defer db.Close()
    db.Exec(io, "CREATE TABLE t(x)").Must()
    var stopped := 0
    for turn in 0..60 {
        before := Rows(a, io, &db)
        tx := db.BeginTx(io, TxKind.Immediate).Must()
        db.Exec(io, "INSERT INTO t VALUES (1)").Must()
        // A commit takes about 400 simulated microseconds, so most deadlines
        // pass between two of its file operations.
        scope s := io.Scope() {
            s.CancelAfter(time.Micros(i64(turn) * 10))
            tx.Commit(io) else e {
                Assert(IsCanceled(e) && tx.IsOpen())
                stopped += 1
                tx.Abandon()
                Assert(Rows(a, io.NoCancel(), &db) == before)
                continue
            }
        }
        Assert(Rows(a, io, &db) == before + 1)
    }
    Assert(stopped > 0 && stopped < 60)
}

test "a commit on a full disk never reads as NotCommitted when it was made" (sys: &System) {
    a := sys.arena
    for wal in [false, true] {
        var sm := sim.Sim.New(a, 12).Must()
        defer sm.Free()
        io := sm.Io()
        db := Open(a, io, "full.db").Must()
        defer db.Close()
        if wal {
            db.EnableWal(io, SyncMode.Full).Must()
        }
        db.Exec(io, "CREATE TABLE t(x); INSERT INTO t VALUES (1)").Must()
        tx := db.BeginTx(io, TxKind.Immediate).Must()
        db.Exec(io, "INSERT INTO t VALUES (2)").Must()
        sm.FailNext(sim.Op.Write, sim.Fault.NoSpace)
        tx.Commit(io) else e {
            // SQLITE_FULL
            Assert(ErrorCode(e).Must() & 0xFF == 13 && tx.State() == TxState.Unknown)
            tx.Abandon()
            Assert(Rows(a, io, &db) == 1)
            db.Exec(io, "INSERT INTO t VALUES (3)").Must()
            continue
        }
        Assert(false)
    }
}

test "a commit beside an unfinished INSERT with RETURNING is Busy until that is reset" (sys: &System) {
    db := Open(sys.arena, sys.io, ":memory:").Must()
    defer db.Close()
    db.Exec(sys.io, "CREATE TABLE t(x)").Must()
    var q := db.Prepare(
        sys.arena,
        sys.io,
        "INSERT INTO t VALUES (1), (2) RETURNING x",
    ).Must()
    defer q.Close()
    tx := db.BeginTx(sys.io, TxKind.Immediate).Must()
    Assert(q.Step(sys.io).Must())
    tx.Commit(sys.io) else e {
        Assert(IsBusy(e) && tx.IsOpen())
        q.Reset()
        tx.Commit(sys.io).Must()
        Assert(Rows(sys.arena, sys.io, &db) == 2)
        return
    }
    Assert(false)
}

test "the helpers are values of functions from Error, and AsError narrows to it" (sys: &System) {
    db := Open(sys.arena, sys.io, ":memory:").Must()
    defer db.Close()
    checks: [5]fn(Error): bool = [IsBusy, IsMisuse, IsOutOfMemory, IsCanceled, IsInterrupted]
    errors: [5]Error = [
        raw_db.Busy,
        raw_db.Misuse,
        OutOfMemory,
        Canceled,
        raw_db.Interrupted,
    ]
    code: fn(Error): ?i32 = ErrorCode
    for i, e in errors {
        wide: AnyError = e
        same := AsError(wide).Must()
        for k, check in checks {
            Assert(check(same) == (i == k))
        }
        Assert(code(same).IsNone())
    }
    db.Exec(sys.io, "no such statement") else e {
        Assert(code(e).Must() == 1)
        return
    }
    Assert(false)
}
