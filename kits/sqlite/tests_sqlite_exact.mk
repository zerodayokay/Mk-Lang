// Why: the lenient readers turn a NULL, a wrong type or damaged text into a
// plausible value. The exact readers exist to refuse all of those, so one
// combination that slips through defeats them.
//
// What: every exact reader against every storage class, before and after a
// lenient reader converted the column, and the calls with no row, a column out
// of range and text that is not UTF-8.
//
// How: one row holds one value of each class, in ValueKind's order.

const Kinds: [5]ValueKind = [
    ValueKind.Int,
    ValueKind.Float,
    ValueKind.Text,
    ValueKind.Blob,
    ValueKind.Null,
]

// Refused is the storage class a WrongType names, after checking the rest of it.
Refused(e: AnyError, col: int, want: ValueKind): ?ValueKind {
    found := AsWrongType(e) else return none
    return if found.col == col && found.want == want { some(found.got) } else { none }
}

// CheckColumn asks for column col, of class Kinds[col], with every exact reader.
CheckColumn(q: &Stmt, col: int) {
    kind := Kinds[col]
    match q.ExactInt(col) {
        ok(v) { Assert(kind == ValueKind.Int && v == 42) }
        err(e) { Assert(kind != ValueKind.Int && Refused(e, col, ValueKind.Int).Must() == kind) }
    }
    match q.ExactFloat(col) {
        ok(v) { Assert(kind == ValueKind.Float && v == 2.5) }
        err(e) { Assert(kind != ValueKind.Float && Refused(
            e,
            col,
            ValueKind.Float,
        ).Must() == kind) }
    }
    match q.ExactStr(col) {
        ok(v) { Assert(kind == ValueKind.Text && v == "héllo") }
        err(e) { Assert(kind != ValueKind.Text && Refused(e, col, ValueKind.Text).Must() == kind) }
    }
    match q.ExactBlob(col) {
        ok(v) { Assert(kind == ValueKind.Blob && v.Len() == 2 && v[0] == 0 && v[1] == 0xFF) }
        err(e) { Assert(kind != ValueKind.Blob && Refused(e, col, ValueKind.Blob).Must() == kind) }
    }
}

CheckEveryClass(sys: &System, encoding: str) {
    conn := Open(sys.arena, sys.io, ":memory:").Must()
    defer conn.Close()
    conn.Exec(sys.io, encoding).Must()
    conn.Exec(sys.io, "CREATE TABLE t(a, b, c, d, e)").Must()
    conn.Exec(sys.io, "INSERT INTO t VALUES (42, 2.5, 'héllo', x'00FF', NULL)").Must()
    var q := conn.Prepare(sys.arena, sys.io, "SELECT a, b, c, d, e FROM t").Must()
    defer q.Close()
    Assert(q.Step(sys.io).Must())
    for col in 0..Kinds.Len() {
        CheckColumn(&q, col)
        // A lenient read leaves its conversion in the column.
        _ = q.Str(col)
        CheckColumn(&q, col)
        _ = q.Int(col)
        _ = q.Float(col)
        _ = q.Blob(col)
        CheckColumn(&q, col)
    }
}

test "every exact reader takes its own storage class and refuses the others" (sys: &System) {
    CheckEveryClass(sys, "PRAGMA encoding = 'UTF-8'")
    CheckEveryClass(sys, "PRAGMA encoding = 'UTF-16le'")
}

test "exact readers tell empty text and an empty blob from NULL" (sys: &System) {
    conn := Open(sys.arena, sys.io, ":memory:").Must()
    defer conn.Close()
    var q := conn.Prepare(
        sys.arena,
        sys.io,
        "SELECT '', x'', zeroblob(3), 'a' || char(0) || 'b'",
    ).Must()
    defer q.Close()
    Assert(q.Step(sys.io).Must())
    Assert(q.ExactStr(0).Must() == "")
    Assert(q.ExactBlob(1).Must().Len() == 0)
    zeros := q.ExactBlob(2).Must()
    Assert(zeros.Len() == 3 && zeros[0] == 0 && zeros[2] == 0)
    Assert(q.ExactStr(3).Must() == "a\u{0}b")
}

test "exact readers fail without a row, past the columns and on text that is not UTF-8" (sys: &System) {
    conn := Open(sys.arena, sys.io, ":memory:").Must()
    defer conn.Close()
    var q := conn.Prepare(sys.arena, sys.io, "SELECT 1, CAST(x'61FF' AS TEXT)").Must()
    defer q.Close()
    match q.ExactInt(0) {
        ok(_) { Assert(false) }
        err(e) { Assert(IsMisuse(AsError(e).Must())) }
    }
    Assert(q.Step(sys.io).Must())
    for col in [-1, 2, 70_000] {
        match q.ExactInt(col) {
            ok(_) { Assert(false) }
            err(e) { Assert(ErrorCode(AsError(e).Must()).Must() == 25) }
        }
    }
    match q.ExactStr(1) {
        err(Utf8Error) {}
        _ { Assert(false) }
    }
    Assert(!q.Step(sys.io).Must())
    match q.ExactInt(0) {
        ok(_) { Assert(false) }
        err(e) { Assert(IsMisuse(AsError(e).Must())) }
    }
}
