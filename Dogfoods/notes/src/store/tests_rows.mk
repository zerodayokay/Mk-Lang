// Why: a notes export must respect a row budget without losing cursor position.
// What: a UTF-8 and binary boundary, a dropped row, and an allocation failure.
// How: use real SQLite in memory and retain snapshots across step and reset.

import std.db.sqlite
import std.mem

test "bounded note export reports exact bytes and preserves a rejected row" (sys: &System) {
    try sqlite.Initialize()
    try sqlite.Initialize()
    db := try sqlite.Open(sys.arena, sys.io, ":memory:")
    defer db.Close()
    sql := "select 'é', x'0001', 3, null union all select '', x'', 4, null"
    var st := try db.Prepare(sys.arena, sys.io, sql)
    defer st.Close()
    match try st.StepRow(sys.io, sys.arena, 3) {
        .TooLarge(bytes) { Assert(bytes == 4) }
        _ { Assert(false) }
    }
    Assert(st.RowBytes() == 4 && st.Str(0) == "é" && st.Blob(1).Len() == 2)
    snapshot := try st.ReadRow(sys.arena)
    match try st.StepRow(sys.io, sys.arena, 0) {
        .Row(cols, bytes) { Assert(bytes == 0 && cols.Len() == 4 && st.Int(2) == 4) }
        _ { Assert(false) }
    }
    match try st.StepRow(sys.io, sys.arena, 0) {
        .Done {}
        _ { Assert(false) }
    }
    st.Reset()
    match try st.StepRow(sys.io, sys.arena, 4) {
        .Row(cols, bytes) { Assert(bytes == 4 && cols.Len() == 4) }
        _ { Assert(false) }
    }
    match snapshot[0] {
        .Text(v) { Assert(v == "é") }
        _ { Assert(false) }
    }
    match snapshot[1] {
        .Blob(v) { Assert(v.Len() == 2 && v[0] == 0 && v[1] == 1) }
        _ { Assert(false) }
    }
}

test "failed note export allocation releases the connection and keeps the row" (sys: &System) {
    db := try sqlite.Open(sys.arena, sys.io, ":memory:")
    defer db.Close()
    var st := try db.Prepare(sys.arena, sys.io, "select zeroblob(65536)")
    defer st.Close()
    limit := mem.Limit.New(sys.heap.Alloc(), 16384)
    var tiny := try Arena.NewIn(limit.Alloc())
    defer tiny.Free()
    _ = st.StepRow(sys.io, &tiny, 65536) else e {
        match e {
            OutOfMemory {}
            _ { Assert(false) }
        }
        Assert(st.RowBytes() == 65536)
        row := try st.ReadRow(sys.arena)
        match row[0] {
            .Blob(v) { Assert(v.Len() == 65536 && v[65535] == 0) }
            _ { Assert(false) }
        }
        return
    }
    Assert(false)
}
