// Why: checking primary keys alone cannot detect a wrong rescale, a
// damaged amount or a missing posting in a report.
// What: validation of each stored row and an independent trial balance.
// How: scan transfers in id order with exact decimals. Compare both
// sides and the posting count to totals from a separate SQL query.

import sql
import sqlite

struct Trial {
    export currency: str
    export outgoing: i64
    export incoming: i64
    export legs: i64
}

gen sql.SQLiteRow(Trial, sqlite.Stmt, sqlite.ColumnValue)

const Legs = "SELECT currency, SUM(CASE WHEN delta<0 THEN -delta ELSE 0 END) AS outgoing, SUM(CASE WHEN delta>0 THEN delta ELSE 0 END) AS incoming, COUNT(*) AS legs FROM posting GROUP BY currency ORDER BY currency"

Transfer.Check(&self): Damaged!void {
    if !ValidKey(self.id) || !ValidKey(self.payer) || !ValidKey(self.payee) ||
        self.payer == self.payee || !ValidMemo(self.memo, 2048) {
        fail Damaged(reason: "invalid stored identity or memo")
    }
    slot := Currency(self.currency) else fail Damaged(reason: "unknown stored currency")
    amount := Quantize(self.original, Places[slot], self.rule, 0) else {
        fail Damaged(reason: "invalid recorded amount or rounding policy")
    }
    var buf: [21]u8 = Zero()
    if amount.units != self.units || Canonical(amount.original, mut buf) != self.original ||
        amount.rounded != (self.rule != "exact") {
        fail Damaged(reason: "stored amount disagrees with its original value")
    }
}

CheckLegs(a: &Arena, io: Io, db: &sqlite.Db, totals: &Turnover): StorageError!void {
    var q := try db.PrepareStrict(a, io, Legs)
    defer q.Close()
    var row := try a.Sub()
    defer row.Free()
    var seen: [5]bool = Zero()
    var legs: i64 = 0
    for {
        match try q.StepRow(io, &row, 3) {
            .Done { break }
            .TooLarge(..) { fail Damaged(reason: "invalid posting currency") }
            .Row(cols, ..) {
                group := try Trial.FromSQLite(&q, cols)
                i := Currency(group.currency) else fail Damaged(reason: "unknown posting currency")
                if seen[i] || group.outgoing != totals.units[i] ||
                    group.incoming != totals.units[i] || group.legs <= 0 ||
                    group.legs > i64(2 * MaxEntries) - legs {
                    fail Damaged(reason: "unbalanced postings")
                }
                seen[i] = true
                legs += group.legs
            }
        }
        row.Reset()
    }
    for i in 0..Currencies.Len() {
        if seen[i] != (totals.units[i] != 0) { fail Damaged(reason: "missing account postings") }
    }
    if legs != 2 * i64(totals.count) { fail Damaged(reason: "wrong posting count") }
}

Audit(a: &Arena, io: Io, db: &sqlite.Db): StorageError!Turnover {
    try CheckVersion(a, io, db)
    {
        var health := try db.Prepare(a, io, "PRAGMA quick_check(1)")
        defer health.Close()
        if !(try health.Step(io)) || health.Str(0) != "ok" {
            fail Damaged(reason: "database check failed")
        }
    }
    var totals: Turnover = Zero()
    {
        var scan := try db.PrepareStrict(a, io, Ordered)
        defer scan.Close()
        var row := try a.Sub()
        defer row.Free()
        for item := try ReadTransfer(&row, io, mut scan) {
            try item.Check()
            totals.Add(
                item.currency,
                item.units,
                0,
            ) else fail Damaged(reason: "stored turnover exceeds limit")
            row.Reset()
        }
    }
    stored := try LoadTurnover(a, io, db)
    if !stored.Same(&totals) { fail Damaged(reason: "turnover mismatch") }
    try CheckLegs(a, io, db, &totals)
    return totals
}
