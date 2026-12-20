// Why: a tag used by several notes contributes once to the store's total.
// What: check empty, overlapping and untagged notes, then remove a row.
// How: scan real SQLite rows so the borrowed text changes at each step.

import std.db.sqlite
import std.mem

test "note statistics count distinct tags across rows" (sys: &System) {
    db := try sqlite.Open(sys.arena, sys.io, ":memory:")
    defer db.Close()
    try db.Exec(sys.io, Schema)
    store := Store.Of(&db)
    empty := try store.Stats(sys.arena, sys.io)
    Assert(empty.notes == 0 && empty.tags == 0 && empty.words == 0 && empty.avg_words == 0.0)
    try db.Exec(sys.io, """
        insert into notes(title, body, tags, key) values
        ('first', 'one two', 'blue green', 'a'),
        ('second', 'three', 'blue red', 'b'),
        ('third', 'four five six', '', 'c')
        """)
    all := try store.Stats(sys.arena, sys.io)
    Assert(all.notes == 3 && all.tags == 3 && all.words == 6 && all.avg_words == 2.0)
    try db.Exec(sys.io, "delete from notes where key = 'a'")
    left := try store.Stats(sys.arena, sys.io)
    Assert(left.notes == 2 && left.tags == 2 && left.words == 4 && left.avg_words == 2.0)
}

// A copy per row would use the entire budget on tag bytes alone.
test "note statistics retain one copy of a repeated tag" (sys: &System) {
    db := try sqlite.Open(sys.arena, sys.io, ":memory:")
    defer db.Close()
    try db.Exec(sys.io, Schema)
    try db.Exec(sys.io, """
        with recursive rows(n) as (values(1) union all select n+1 from rows where n < 1024)
        insert into notes(title, body, tags, key)
        select 'row'||n, 'word', '12345678901234567890123456789012', 'key'||n from rows
        """)
    store := Store.Of(&db)
    budget := mem.Limit.New(sys.heap.Alloc(), 32768)
    var arena := try Arena.NewIn(budget.Alloc())
    onerr arena.Free()
    initial := budget.Bytes()
    stats := try store.Stats(&arena, sys.io)
    Assert(stats.notes == 1024 && stats.tags == 1 && stats.words == 1024)
    Assert(budget.Bytes() == initial)
    arena.Free()
    Assert(budget.Bytes() == 0)
}
