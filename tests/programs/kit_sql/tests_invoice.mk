// Why: the introduction should work without a driver.
// What: the example from the sql Kit guide.
// How: read one explicitly typed projection and retain a copy.

import sql

struct Invoice {
    export id: str
    export cents: i64
    export memo: ?str
}

gen sql.Row(Invoice)

test "SQL read an invoice" (sys: &System) {
    names := ["id", "cents", "memo"]
    data := [sql.Cell.Text(v: "a"), sql.Cell.Int(v: 1250), sql.Cell.Null]
    row := sql.Record(columns: &names, cells: &data)
    invoice := try Invoice.Decode(row)
    saved := try invoice.CopyRow(sys.arena)
    Assert(saved.id == "a" && saved.cents == 1250 && saved.memo.IsNone())
}
