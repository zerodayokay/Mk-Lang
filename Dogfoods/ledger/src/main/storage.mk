// Why: one transfer represents two opposite postings. A transaction must
// never leave only one leg or replace an earlier record under the same id.
//
// What: the schema, generated projections and reusable statement helpers.
//
// How: keep one immutable row per transfer and derive both postings in a
// view. Covering indexes support per-currency turnover and account reads.
// The caller owns the transaction, prepared statements and row arena.

import sql
import sqlite

const Tables = [
    "CREATE TABLE transfer(id TEXT PRIMARY KEY NOT NULL, posted_ns INTEGER NOT NULL, payer TEXT NOT NULL, payee TEXT NOT NULL, currency TEXT NOT NULL, original TEXT NOT NULL, units INTEGER NOT NULL CHECK(units>0), rule TEXT NOT NULL, memo TEXT NOT NULL, CHECK(payer<>payee)) STRICT, WITHOUT ROWID",
    "CREATE VIEW posting AS SELECT id, currency, payer AS account, -units AS delta FROM transfer UNION ALL SELECT id, currency, payee AS account, units AS delta FROM transfer",
]

const Indexes = [
    "CREATE INDEX paid ON transfer(currency,payer,units)",
    "CREATE INDEX received ON transfer(currency,payee,units)",
]

const Schema = [
    sql.Migration(version: 1, name: "transfers", statements: &Tables),
    sql.Migration(version: 2, name: "report indexes", statements: &Indexes),
]

const Lookup = "SELECT id,posted_ns,payer,payee,currency,original,units,rule,memo FROM transfer WHERE id=?1"
const Insert = "INSERT INTO transfer(id,posted_ns,payer,payee,currency,original,units,rule,memo) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9)"
const Ordered = "SELECT id,posted_ns,payer,payee,currency,original,units,rule,memo FROM transfer ORDER BY id"
const Gross = "SELECT currency,COUNT(*) AS n,SUM(units) AS total FROM transfer GROUP BY currency ORDER BY currency"
const RowBudget = 2304

struct Transfer {
    export id: str
    export posted_ns: i64
    export payer: str
    export payee: str
    export currency: str
    export original: str
    export units: i64
    export rule: str
    export memo: str
}

struct Group {
    export currency: str
    export n: i64
    export total: i64
}

struct StampRow {
    export version: i64
    export name: str
    export digest: []u8
}

gen sql.SQLiteMigrations(sqlite.Db, sqlite.Error)
gen sql.SQLiteRow(Transfer, sqlite.Stmt, sqlite.ColumnValue)
gen sql.SQLiteRow(Group, sqlite.Stmt, sqlite.ColumnValue)
gen sql.SQLiteRow(StampRow, sqlite.Stmt, sqlite.ColumnValue)

error Damaged(reason: str)
type StorageError = sqlite.Error | sql.Mismatch | sql.MigrationError | Damaged

// Read commands use a read-only connection. They must neither create a
// missing file nor silently use an older schema.
CheckVersion(a: &Arena, io: Io, db: &sqlite.Db): StorageError!void {
    var history := try sql.History.Start(&Schema)
    var q := try db.PrepareStrict(
        a,
        io,
        "SELECT version,name,digest FROM main.mk_migrations ORDER BY version",
    )
    defer q.Close()
    var row := try a.Sub()
    defer row.Free()
    for {
        match try q.StepRow(io, &row, 4128) {
            .Done { break }
            .TooLarge(..) { fail Damaged(reason: "oversized schema history") }
            .Row(cols, ..) {
                item := try StampRow.FromSQLite(&q, cols)
                if item.digest.Len() != 32 { fail Damaged(reason: "invalid migration digest") }
                var digest: [32]u8 = [0; 32]
                (mut digest[..]).CopyFrom(item.digest)
                try history.Accept(sql.Stamp(version: item.version, name: item.name, digest))
            }
        }
        row.Reset()
    }
    if history.Remaining().Len() != 0 { fail Damaged(reason: "schema needs an upgrade") }
}

Transfer.Same(&self, other: &Transfer): bool {
    return self.id == other.id && self.posted_ns == other.posted_ns &&
        self.payer == other.payer && self.payee == other.payee &&
        self.currency == other.currency && self.original == other.original &&
        self.units == other.units && self.rule == other.rule && self.memo == other.memo
}

ReadTransfer(a: &Arena, io: Io, q: mut sqlite.Stmt): StorageError!?Transfer from a {
    return match try q.StepRow(io, a, RowBudget) {
        .Done { none }
        .TooLarge(..) { fail Damaged(reason: "oversized transfer") }
        .Row(cols, ..) { some(try Transfer.FromSQLite(&q, cols)) }
    }
}

LoadTurnover(a: &Arena, io: Io, db: &sqlite.Db): StorageError!Turnover {
    var q := try db.PrepareStrict(a, io, Gross)
    defer q.Close()
    var row := try a.Sub()
    defer row.Free()
    var t: Turnover = Zero()
    for {
        match try q.StepRow(io, &row, 3) {
            .Done { return t }
            .TooLarge(..) { fail Damaged(reason: "invalid currency width") }
            .Row(cols, ..) {
                group := try Group.FromSQLite(&q, cols)
                i := Currency(group.currency) else fail Damaged(reason: "unknown currency")
                if group.n <= 0 || group.n > i64(MaxEntries - t.count) || group.total <= 0 {
                    fail Damaged(reason: "invalid turnover")
                }
                t.units[i] = group.total
                t.count += int(group.n)
            }
        }
        row.Reset()
    }
}

Seen(
    a: &Arena, io: Io, q: mut sqlite.Stmt, item: &Transfer, line: i64,
): StorageError|Rejected!bool {
    q.Reset()
    try q.BindText(1, item.id)
    old := try ReadTransfer(a, io, q) else return false
    if !old.Same(item) {
        fail Rejected(
            line,
            reason: "transfer id conflicts with an earlier record",
        )
    }
    return true
}

Save(io: Io, db: &sqlite.Db, stmt: mut sqlite.Stmt, item: &Transfer): StorageError!void {
    stmt.Reset()
    try {
        stmt.BindText(1, item.id)
        stmt.BindInt(2, item.posted_ns)
        stmt.BindText(3, item.payer)
        stmt.BindText(4, item.payee)
        stmt.BindText(5, item.currency)
        stmt.BindText(6, item.original)
        stmt.BindInt(7, item.units)
        stmt.BindText(8, item.rule)
        stmt.BindText(9, item.memo)
    }
    if try stmt.Step(io) || db.Changes() != 1 {
        fail Damaged(reason: "insert did not save one transfer")
    }
}
