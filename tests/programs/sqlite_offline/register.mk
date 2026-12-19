// Why: a searchable register needs its index and the rows to agree after
// an interrupted update or an upgrade from a database without search.
// What: an append-only table, a second migration for FTS5, Add and Find.
// How: backfill existing rows, index each insert in the same statement,
// bind input as parameters and reuse one result arena for the report.

import sql
import sqlite

const Base = [
    "CREATE TABLE expense(id INTEGER PRIMARY KEY, reference TEXT NOT NULL UNIQUE, cents INTEGER NOT NULL, memo TEXT NOT NULL) STRICT",
]
const Search = [
    "CREATE VIRTUAL TABLE expense_fts USING fts5(memo,content='expense',content_rowid='id')",
    "INSERT INTO expense_fts(expense_fts) VALUES('rebuild')",
    "CREATE TRIGGER expense_added AFTER INSERT ON expense BEGIN INSERT INTO expense_fts(rowid,memo) VALUES(new.id,new.memo); END",
]
const Plan = [
    sql.Migration(version: 1, name: "expense", statements: &Base),
    sql.Migration(version: 2, name: "search", statements: &Search),
]

Options(): sqlite.WalOptions {
    var options := sqlite.DefaultWalOptions
    options.readers = 1
    options.sync = sqlite.SyncMode.Full
    return options
}

Add(a: &Arena, io: Io, db: &sqlite.Db, reference: str, cents: i64, memo: str): sqlite.Error!void {
    var insert := try db.PrepareStrictCached(a, io,
        "INSERT INTO expense(reference,cents,memo) VALUES(?1,?2,?3)")
    defer insert.Close()
    try insert.BindText(1, reference)
    try insert.BindInt(2, cents)
    try insert.BindText(3, memo)
    _ = try insert.Step(io)
}

struct Expense {
    export reference: str
    export cents: i64
    export memo: str
}

gen sql.SQLiteRow(Expense, sqlite.Stmt, sqlite.ColumnValue)

Find(a: &Arena, io: Io, db: &sqlite.Db, query: str, out: mut Writer): Error!int {
    var search := try db.PrepareStrictCached(a, io,
        "SELECT e.reference,e.cents,e.memo FROM expense_fts JOIN expense e ON e.id=expense_fts.rowid WHERE expense_fts MATCH ?1 ORDER BY e.reference LIMIT 100")
    defer search.Close()
    try search.BindText(1, query)
    var row := try a.Sub()
    defer row.Free()
    var count := 0
    for {
        match try search.StepRow(io, &row, 4160) {
            .Done { return count }
            .TooLarge(..) { fail Oversize }
            .Row(cols, ..) {
                item := try Expense.FromSQLite(&search, cols)
                try Print(out, "{item.reference}\t{item.cents}\t{item.memo}\n", (item))
                count += 1
            }
        }
        row.Reset()
    }
}
