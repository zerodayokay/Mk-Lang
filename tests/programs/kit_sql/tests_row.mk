// Why: a driver can release a row as soon as its caller asks for another.
// What: typed borrowed and copied projections, nulls and schema errors.
// How: build rows in a short-lived arena and check selected copies after
// clearing it. Malformed fixtures must not become partial application data.

import sql
import std.mem

export struct Entry {
    export id: i64
    export note: ?str
    export file: []u8
    export visible: bool
    export count: ?int
    export score: f64
}

gen sql.Row(Entry)

test "SQL decode borrows fields and copies the selected row" (sys: &System) {
    var tmp := try Arena.New(sys.heap)
    defer tmp.Free()
    labels := ["id", "note", "file", "visible", "count", "score"]
    note := try tmp.Dup("payment")
    raw := try sql.CopyBytes(&tmp, "a\x00b".AsBytes())
    values := [
        sql.Cell.Int(v: -42), sql.Cell.Text(v: note), sql.Cell.Bytes(v: raw),
        sql.Cell.Bool(v: true), sql.Cell.Null, sql.Cell.Float(v: 1.5),
    ]
    row := sql.Record(columns: &labels, cells: &values)
    v := try Entry.Decode(row)
    Assert(v.id == -42 && v.note.Must() == "payment" && v.count.IsNone())
    saved := try Entry.DecodeCopy(sys.arena, row)
    tmp.Reset()
    Assert(saved.id == -42 && saved.note.Must() == "payment")
    Assert(saved.file.Len() == 3 && saved.file[1] == 0 && saved.file[2] == 98)
    Assert(saved.visible && saved.count.IsNone() && saved.score == 1.5)
}

struct Totals {
    export count: int
    export cents: ?i64
    export paid: ?bool
    export score: ?f64
}

gen sql.Row(Totals)

test "SQL missing columns differ from SQL NULL, wrong names and types" (sys: &System) {
    labels := ["count", "cents", "paid", "score"]
    values := [sql.Cell.Int(v: 0), sql.Cell.Null, sql.Cell.Null, sql.Cell.Null]
    row := sql.Record(columns: &labels, cells: &values)
    v := try Totals.DecodeCopy(sys.arena, row)
    Assert(v.count == 0 && v.cents.IsNone() && v.paid.IsNone() && v.score.IsNone())
    for i in 0..4 {
        Expect(sql.Record(columns: labels[..i], cells: &values), sql.Problem.Width, i)
        Expect(sql.Record(columns: &labels, cells: values[..i]), sql.Problem.Width, i)
        var names := labels
        names[i] = labels[(i + 1) % 4]
        Expect(sql.Record(columns: &names, cells: &values), sql.Problem.Name, i)
        var wrong := values
        wrong[i] = sql.Cell.Text(v: "0")
        Expect(sql.Record(columns: &labels, cells: &wrong), sql.Problem.Type, i)
    }
    Expect(sql.Record(columns: &labels, cells: &[sql.Cell.Null; 4]), sql.Problem.Null, 0)
    Expect(sql.Record(columns: &labels, cells: &[sql.Cell.Null; 5]), sql.Problem.Width, 4)
}

Expect(row: sql.Record, want: sql.Problem, pos: int) {
    _ = Totals.Decode(row) else e {
        match e { sql.Mismatch(problem, column) { Assert(problem == want && pos == column) } }
        return
    }
    Assert(false)
}

struct Payload {
    export title: str
    export bytes: ?[]u8
}

gen sql.Row(Payload)

test "SQL copy failures preserve inputs, allow retry and release storage" (sys: &System) {
    var text := Text.New(sys.arena)
    for _ in 0..8192 { try text.Push("x") }
    title := text.Done()
    labels := ["title", "bytes"]
    cells := [sql.Cell.Text(v: title), sql.Cell.Bytes(v: title.AsBytes())]
    row := sql.Record(columns: &labels, cells: &cells)
    for persistent in [false, true] {
        var reached := false
        for at in 1..12 {
            counted := mem.Counting.New(sys.heap.Alloc())
            failer := if persistent { mem.Failing.NewFrom(counted.Alloc(), at) } else {
                mem.Failing.New(counted.Alloc(), at)
            }
            var a := try Arena.NewIn(failer.Alloc())
            before := failer.Requests()
            for _ in 0..128 {
                decoded := Payload.Decode(row).Must()
                Assert(decoded.title == title && decoded.bytes.Must().Len() == 8192)
            }
            Assert(failer.Requests() == before)
            match Payload.DecodeCopy(&a, row) {
                ok(p) {
                    Assert(p.title == title && p.bytes.Must().Len() == 8192)
                    reached = failer.Failed() == 0
                }
                err(e) {
                    match e {
                        OutOfMemory {
                            Assert(failer.Failed() > 0)
                            if !persistent {
                                retry := Payload.DecodeCopy(&a, row).Must()
                                Assert(retry.title == title && retry.bytes.Must()[8191] == 120)
                            }
                        }
                        _ { Assert(false) }
                    }
                }
            }
            a.Free()
            Assert(counted.Live() == 0 && counted.Bytes() == 0)
            Assert((try Payload.Decode(row)).title == title)
            if reached {
                Assert(at >= 3)
                try sys.Print("SQL row points={n} persistent={persistent} peak={peak}\n",
                    (n: at - 1, persistent, peak: counted.Peak()))
                break
            }
        }
        Assert(reached)
    }
}
