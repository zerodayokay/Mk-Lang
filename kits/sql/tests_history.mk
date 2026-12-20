// Why: migration history must reject drift before the next change runs.
// What: prefix, order, edit and retry tests for migrations and fixtures.
// How: stream every prefix, alter each byte of the stored digest and
// compare against independently framed SHA-256 bytes.

test "SQL history verifies every prefix and rejects all digest edits" {
    statements := ["CREATE TABLE t(id BIGINT)", "INSERT INTO t VALUES (1)"]
    first := Migration(version: 2, name: "step", statements: &statements)
    var plan := [first; 24]
    var applied := [first.Stamp(); 24]
    for i in 0..24 {
        plan[i] = Migration(version: i64(i * 10 + 2), name: "step", statements: &statements)
        applied[i] = plan[i].Stamp()
    }
    // Python hashlib.sha256 over two length-prefixed UTF-8 strings.
    expected: [32]u8 = [
        248, 234, 162, 111, 64, 174, 168, 13, 115, 4, 181, 137, 116, 94, 126, 221,
        209, 125, 94, 143, 210, 88, 11, 152, 64, 46, 16, 43, 215, 199, 33, 89,
    ]
    for i in 0..32 { Assert(applied[0].digest[i] == expected[i]) }
    for i in 0..25 {
        rest := try Pending(plan[..], applied[..i])
        Assert(rest.Len() == 24 - i)
        if i < 24 { Assert(rest[0].version == plan[i].version) }
    }
    var h := try History.Start(plan[..])
    for i in 0..24 {
        for j in 0..32 {
            var edited := applied[i]
            edited.digest[j] ^= 1
            match h.Accept(edited) {
                ok(_) { Assert(false) }
                err(e) { match e {
                    Conflict(reason, index) { Assert(reason == Drift.Digest && index == i) }
                } }
            }
        }
        Assert(h.Remaining().Len() == 24 - i)
        try h.Accept(applied[i])
    }
    Assert(h.Remaining().Len() == 0)
    h.Accept(applied[0]) else e {
        match e { Conflict(reason, index) { Assert(reason == Drift.Extra && index == 24) } }
        return
    }
    Assert(false)
}

ExpectConflict(plan: []Migration, stamps: []Stamp, want: Drift, at: int) {
    _ = Pending(plan, stamps) else e {
        match e { Conflict(reason, index) { Assert(reason == want && index == at) } }
        return
    }
    Assert(false)
}

test "SQL history checks the entire plan and statement boundaries" {
    left := ["ab", "c"]
    right := ["a", "bc"]
    x := Migration(version: 1, name: "x", statements: &left)
    y := Migration(version: 3, name: "y", statements: &right)
    steps := [x, y]
    var s := x.Stamp()
    ExpectConflict(&steps, &[y.Stamp()], Drift.Version, 0)
    ExpectConflict(&steps, &[s, s], Drift.Version, 1)
    s.name = "z"
    ExpectConflict(&steps, &[s], Drift.Name, 0)
    s.name = "x"
    s.digest = y.Stamp().digest
    ExpectConflict(&steps, &[s], Drift.Digest, 0)
    empty: [0]Stamp = []
    ExpectConflict(&[x, x], &empty, Drift.PlanOrder, 1)
    ExpectConflict(&[y, x], &empty, Drift.PlanOrder, 1)
    var invalid := y
    invalid.version = 0
    ExpectConflict(&[invalid], &empty, Drift.PlanOrder, 0)
    invalid = y
    invalid.name = "  "
    ExpectConflict(&[x, invalid], &empty, Drift.EmptyName, 1)
    invalid = y
    invalid.statements = y.statements[..0]
    ExpectConflict(&[x, invalid], &empty, Drift.EmptyChange, 1)
    for text in ["", "  \r\n", "SELECT\x00 1"] {
        item := [text]
        invalid2 := Migration(version: 3, name: "y", statements: &item)
        ExpectConflict(&[x, invalid2], &empty, Drift.InvalidStatement, 1)
    }
    Assert((Pending(steps[..0], &empty).Must()).Len() == 0)
}

test "SQL fixtures check rows without coercion or unchecked offsets" {
    columns := ["key", "id", "flag", "ratio", "payload", "note"]
    cells := [
        Cell.Text(v: "x"), Cell.Int(v: 42), Cell.Bool(v: true),
        Cell.Float(v: 1.25), Cell.Bytes(v: "one".AsBytes()), Cell.Null,
        Cell.Text(v: "y"), Cell.Int(v: 43), Cell.Bool(v: false),
        Cell.Float(v: 2.0), Cell.Bytes(v: "two".AsBytes()), Cell.Text(v: ""),
    ]
    for i in 0..13 {
        match Fixture.New(&columns, cells[..i]) {
            ok(f) { Assert(i % 6 == 0 && f.Len() == i / 6) }
            err(_) { Assert(i % 6 != 0) }
        }
    }
    match Fixture.New(columns[..0], &cells) {
        ok(_) { Assert(false) }
        err(_) {}
    }
    f := Fixture.New(&columns, &cells).Must()
    for i in [-1, 2, 9_223_372_036_854_775_807] { Assert(f.At(i).IsNone()) }
    a := f.At(0).Must()
    b := f.At(1).Must()
    a.Compare(a).Must()
    b.Compare(b).Must()
    for i in 0..6 {
        var actual := cells
        actual[i] = actual[i + 6]
        match a.Compare(Record(columns: &columns, cells: actual[..6])) {
            ok(_) { Assert(false) }
            err(e) {
                match e { Mismatch(problem, column) {
                    Assert(column == i)
                    Assert(problem == (if i == 5 { Problem.Type } else { Problem.Value }))
                } }
            }
        }
    }
}
