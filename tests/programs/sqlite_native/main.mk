// Why: kit_sqlitenative_test.go needs a database program it can stop, starve of
// disk space and run twice at once.
//
// What: commands that make a database, change it in one transaction, hold its
// write lock, copy it and check it.
//
// How: every row of table t holds the same val, and one transaction adds 1 to
// all of them. Rows that differ show a transaction that was cut in two.

import sqlite
import sqlitenative
import std.fs
import std.proc
import std.time

extern faults_install(): i32
extern faults_arm(action: i32, turn: i32)
extern faults_count(): i32
extern faults_trace(): *u8

const Nothing: i32 = 0
const FailOnce: i32 = 3
const FullFrom: i32 = 4

error BadUse
type Error = sqlite.AnyError | WriteError | ReadError | BadUse

Arm(action: i32, turn: i32) {
    unsafe "one thread uses the layer while the faults are armed" {
        faults_arm(action, turn)
    }
}

Count(): i32 {
    unsafe "reads a counter that no other thread writes" {
        return faults_count()
    }
}

Trace(): str {
    unsafe "the trace is ASCII and ends in a NUL" {
        return str.FromC(faults_trace())
    }
}

export Main(sys: &System): int {
    Run(sys) else e {
        sys.PrintErr("faults: {e}\n", (e)) else {}
        return 1
    }
    return 0
}

Run(sys: &System): Error!void {
    args := sys.args
    if args.Len() < 3 {
        fail BadUse
    }
    try sqlitenative.Register()
    unsafe "the layer is registered, and no connection uses it yet" {
        if faults_install() != 0 {
            fail BadUse
        }
    }
    match args[1] {
        "make" { try Make(sys, args[2], args[3]) }
        "commit" {
            action := try Number(args[5])
            try CommitOne(sys, args[2], args[3], args[4], action, try Number(args[6]))
        }
        "refuse" { try Refuse(sys, args[2], args[3]) }
        "refusetwo" { try RefuseTwo(sys, args[2], args[3], args[4]) }
        "refusebare" { try RefuseBare(sys, args[2], args[3]) }
        "check" { try Check(sys, args[2..]) }
        "hold" { try Hold(sys, args[2]) }
        "try" { try TryWrite(sys, args[2]) }
        "write" { WriteOn(sys, args[2], try Number(args[3])) }
        "copy" { try Copy(sys, args[2], args[3], args[4]) }
        "copycut" { try CopyCut(sys, args[2], args[3], try Number(args[4])) }
        "copyrefuse" { try CopyRefuse(sys, args[2], args[3]) }
        _ { fail BadUse }
    }
}

Number(s: str): BadUse!i32 {
    n := s.ParseInt() else fail BadUse
    return Trunc[i32](n)
}

// Make creates a database of 60 rows, 15 pages of 4,096 bytes.
Make(sys: &System, path: str, mode: str): Error!void {
    db := try sqlitenative.Open(sys.arena, sys.io, path)
    defer db.Close()
    try db.Exec(sys.io, try sys.arena.Fmt("PRAGMA journal_mode = {mode}", (mode)))
    try db.Exec(
        sys.io,
        "CREATE TABLE t(x INTEGER PRIMARY KEY, val INTEGER NOT NULL, pad BLOB NOT NULL)",
    )
    try db.Exec(
        sys.io,
        "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 60) INSERT INTO t SELECT i, 0, zeroblob(900) FROM n",
    )
}

// Ready opens path with the journal mode and flush level a commit is to run in.
Ready(sys: &System, path: str, mode: str, sync: str): Error!sqlite.Db {
    db := try sqlitenative.OpenExisting(sys.arena, sys.io, path)
    onerr db.Close()
    set := try sys.arena.Fmt(
        "PRAGMA journal_mode = {mode}; PRAGMA synchronous = {sync}",
        (mode, sync),
    )
    try db.Exec(sys.io, set)
    try db.SetBusyTimeout(sys.io, 10_000)
    // Reading once opens every file that is not part of the commit.
    _ = try Look(sys, &db)
    return db
}

Bump(io: Io, db: &sqlite.Db): sqlite.Error!void {
    tx := try db.BeginTx(io, sqlite.TxKind.Immediate)
    onerr tx.Abandon()
    try db.Exec(io, "UPDATE t SET val = val + 1")
    try tx.Commit(io)
}

CommitOne(sys: &System, path: str, mode: str, sync: str, action: i32, turn: i32): Error!void {
    db := try Ready(sys, path, mode, sync)
    defer db.Close()
    Arm(action, turn)
    try Bump(sys.io, &db)
    n := Count()
    trace := try sys.arena.Dup(Trace())
    Arm(Nothing, 0)
    try sys.Print("{n} {trace}\n", (n, trace))
}

Look(sys: &System, db: &sqlite.Db): Error!i64 {
    return try LookIn(sys, db, "main")
}

// LookIn is the one val that every row of the attached database schema holds, or
// -1 when rows differ or a file is damaged.
LookIn(sys: &System, db: &sqlite.Db, schema: str): Error!i64 {
    var q := try db.Prepare(
        sys.arena,
        sys.io,
        try sys.arena.Fmt(
            "SELECT min(val), max(val), count(*), (SELECT group_concat(integrity_check) FROM pragma_integrity_check) FROM {schema}.t",
            (schema),
        ),
    )
    defer q.Close()
    _ = try q.Step(sys.io)
    whole := (try q.ExactStr(3)) == "ok" && (try q.ExactInt(2)) == 60
    lo := try q.ExactInt(0)
    return if whole && lo == try q.ExactInt(1) { lo } else { -1 }
}

Check(sys: &System, paths: []str): Error!void {
    for path in paths {
        db := try sqlitenative.OpenExisting(sys.arena, sys.io, path)
        defer db.Close()
        try sys.Print("{n}\n", (n: try Look(sys, &db)))
    }
}

// Attempt runs sql in a transaction with a fault armed. It returns what became
// of the transaction, and whether the fault's turn came.
Attempt(
    io: Io,
    db: &sqlite.Db,
    sql: str,
    action: i32,
    turn: i32,
): sqlite.Error!(state: sqlite.TxState, reached: bool) {
    tx := try db.BeginTx(io, sqlite.TxKind.Immediate)
    Arm(action, turn)
    var ran := true
    db.Exec(io, sql) else {
        ran = false
    }
    if ran {
        tx.Commit(io) else {
            Arm(Nothing, 0)
            return (state: Finish(io, tx), reached: true)
        }
        reached := Count() >= turn
        Arm(Nothing, 0)
        return (state: sqlite.TxState.Committed, reached)
    }
    Arm(Nothing, 0)
    return (state: Finish(io, tx), reached: true)
}

// Finish ends a transaction whose statement or commit failed and returns what
// became of it.
Finish(io: Io, tx: sqlite.Tx): sqlite.TxState {
    tx.Rollback(io) else {
        state := tx.State()
        tx.Abandon()
        return state
    }
    return sqlite.TxState.NotCommitted
}

const Change = "UPDATE t SET val = val + 1"

// Refuse runs one transaction with each of its writes refused as by a full disk,
// that one and all that follow, then with each of its file operations refused
// alone. The rows must stay whole, they must agree with what the Tx says of its
// end, and the same connection must commit next. It prints how many attempts
// failed, how many of those ended as Unknown, and in how many of those the
// change had been made.
Refuse(sys: &System, path: str, mode: str): Error!void {
    db := try Ready(sys, path, mode, "EXTRA")
    defer db.Close()
    for action in [FullFrom, FailOnce] {
        var refused := 0
        var unknown := 0
        var made := 0
        var turn: i32 = 1
        for {
            before := try Look(sys, &db)
            got := try Attempt(sys.io, &db, Change, action, turn)
            after := try Look(sys, &db)
            Assert(before >= 0 && (after == before || after == before + 1))
            match got.state {
                .Committed { Assert(after == before + 1) }
                .NotCommitted { Assert(after == before) }
                .Unknown {
                    unknown += 1
                    made += int(after - before)
                }
                .Open { Assert(false) }
            }
            if got.state != sqlite.TxState.Committed {
                refused += 1
            }
            try Bump(sys.io, &db)
            Assert((try Look(sys, &db)) == after + 1)
            if !got.reached {
                break
            }
            turn += 1
        }
        try sys.Print("{refused} {unknown} {made}\n", (refused, unknown, made))
    }
}

// RefuseTwo does the same with one transaction over two attached databases. It
// prints how many attempts failed, how many of those ended as Unknown, and how
// many of those had changed one database only.
RefuseTwo(sys: &System, path: str, other: str, mode: str): Error!void {
    db := try Ready(sys, path, mode, "EXTRA")
    defer db.Close()
    try db.Exec(
        sys.io,
        try sys.arena.Fmt(
            "ATTACH '{other}' AS b; PRAGMA b.journal_mode = {mode}; PRAGMA b.synchronous = EXTRA",
            (other, mode),
        ),
    )
    _ = try LookIn(sys, &db, "b")
    change := "UPDATE main.t SET val = val + 1; UPDATE b.t SET val = val + 1"
    for action in [FullFrom, FailOnce] {
        var refused := 0
        var unknown := 0
        var torn := 0
        var turn: i32 = 1
        for {
            a0 := try LookIn(sys, &db, "main")
            b0 := try LookIn(sys, &db, "b")
            got := try Attempt(sys.io, &db, change, action, turn)
            a := (try LookIn(sys, &db, "main")) - a0
            b := (try LookIn(sys, &db, "b")) - b0
            Assert(a0 >= 0 && b0 >= 0 && (a == 0 || a == 1) && (b == 0 || b == 1))
            match got.state {
                .Committed { Assert(a == 1 && b == 1) }
                .NotCommitted { Assert(a == 0 && b == 0) }
                .Unknown {
                    unknown += 1
                    torn += if a != b { 1 } else { 0 }
                }
                .Open { Assert(false) }
            }
            if got.state != sqlite.TxState.Committed {
                refused += 1
            }
            if !got.reached {
                break
            }
            turn += 1
        }
        try sys.Print("{refused} {unknown} {torn}\n", (refused, unknown, torn))
    }
}

// RefuseBare fills the disk in the middle of a commit that has no journal on it.
// SQLite cannot undo what it has written then, so the Tx must not say
// NotCommitted.
RefuseBare(sys: &System, path: str, mode: str): Error!void {
    db := try Ready(sys, path, mode, "EXTRA")
    defer db.Close()
    got := try Attempt(sys.io, &db, Change, FullFrom, 5)
    try sys.Print("{u} {n}\n", (u: got.state == sqlite.TxState.Unknown, n: try Look(sys, &db)))
}

// Hold takes the write lock, says so, and commits when its input ends.
Hold(sys: &System, path: str): Error!void {
    db := try sqlitenative.OpenExisting(sys.arena, sys.io, path)
    defer db.Close()
    tx := try db.BeginTx(sys.io, sqlite.TxKind.Immediate)
    onerr tx.Abandon()
    try db.Exec(sys.io, "UPDATE t SET val = val + 1")
    try sys.Print("held\n", ())
    try sys.Stdout().Flush()
    var input := sys.Stdin()
    _ = try input.Line(sys.arena)
    try tx.Commit(sys.io)
}

// TryWrite says whether the write lock is free.
TryWrite(sys: &System, path: str): Error!void {
    db := try sqlitenative.OpenExisting(sys.arena, sys.io, path)
    defer db.Close()
    tx := db.BeginTx(sys.io, sqlite.TxKind.Immediate) else e {
        if !sqlite.IsBusy(e) {
            fail e
        }
        try sys.Print("busy\n", ())
        return
    }
    tx.Abandon()
    try sys.Print("free\n", ())
}

// WriteOn changes the database again and again. It ends the process when nobody
// needs that any more: its standard input ends, which the system sees to when
// the process that started it is gone, or the seconds are over.
WriteOn(sys: &System, path: str, seconds: i32) {
    scope s := sys.io.Scope() {
        s.go Writes(sys.heap, sys.io, path, time.Seconds(i64(seconds)))
        var buf: [16]u8 = [0; 16]
        var input := sys.Stdin()
        _ = input.ReadAll(mut buf[..]) else { 0 }
        proc.Exit(0)
    }
}

Writes(h: &Heap, io: Io, path: str, limit: time.Duration) {
    WritesFor(h, io, path, limit) else {
        proc.Exit(1)
    }
    proc.Exit(0)
}

WritesFor(h: &Heap, io: Io, path: str, limit: time.Duration): Error!void {
    a := try Arena.New(h)
    defer a.Free()
    db := try sqlitenative.OpenExisting(&a, io, path)
    defer db.Close()
    try db.SetBusyTimeout(io, 10_000)
    start := time.Now(io)
    for time.Now(io).Since(start).Nanos() < limit.Nanos() {
        try Bump(io, &db)
        try io.Sleep(time.Millis(1))
    }
}

SmallSteps(): sqlite.BackupOptions {
    var o := sqlite.DefaultBackupOptions
    o.step_pages = 2
    o.max_restarts = 1000
    return o
}

// Copy makes n backups named prefix0, prefix1 and so on.
Copy(sys: &System, path: str, prefix: str, n: str): Error!void {
    db := try sqlitenative.OpenExisting(sys.arena, sys.io, path)
    defer db.Close()
    try db.SetBusyTimeout(sys.io, 10_000)
    opts := SmallSteps()
    for i in 0..try Number(n) {
        try db.BackupTo(sys.arena, sys.io, try sys.arena.Fmt("{prefix}{i}", (prefix, i)), &opts)
    }
}

// CopyCut ends the process at one file operation of a backup.
CopyCut(sys: &System, path: str, to: str, turn: i32): Error!void {
    db := try sqlitenative.OpenExisting(sys.arena, sys.io, path)
    defer db.Close()
    opts := SmallSteps()
    _ = try Look(sys, &db)
    Arm(1, turn)
    try db.BackupTo(sys.arena, sys.io, to, &opts)
    n := Count()
    Arm(Nothing, 0)
    try sys.Print("{n}\n", (n))
}

// CopyRefuse refuses each file operation of a backup in turn, alone and as a
// full disk. Every backup but the last must fail and leave nothing in dir.
CopyRefuse(sys: &System, path: str, dir: str): Error!void {
    db := try sqlitenative.OpenExisting(sys.arena, sys.io, path)
    defer db.Close()
    opts := SmallSteps()
    to := try sys.arena.Fmt("{dir}/copy.db", (dir))
    for action in [FullFrom, FailOnce] {
        var turn: i32 = 1
        for {
            Arm(action, turn)
            var failed := false
            db.BackupTo(sys.arena, sys.io, to, &opts) else {
                failed = true
            }
            reached := Count() >= turn
            Arm(Nothing, 0)
            if !reached {
                Assert(!failed)
                try fs.Remove(sys.io, to)
                break
            }
            Assert(failed && Empty(sys, dir))
            turn += 1
        }
        try sys.Print("{n}\n", (n: turn - 1))
    }
}

Empty(sys: &System, dir: str): bool {
    d := fs.Dir.Open(sys.io, dir).Must()
    var open := d
    defer open.Close()
    return open.Next(sys.arena, sys.io).Must().IsNone()
}
