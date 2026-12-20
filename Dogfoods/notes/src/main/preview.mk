// Why: before importing a file, report its storage footprint and titles
// that collide under the database's own normalizer.
// What: a preview in a fresh simulated filesystem. No persistent database
// is opened. A step budget bounds the optional pairwise comparison.
// How: insert the complete input in one write transaction, verify it from
// a second connection and return that connection even on interruption.

import std.db.sqlite
import std.sim
import src.notes
import src.store.cext

const StageSchema: str = """
    create table incoming (
        id integer primary key,
        label text not null,
        kib real not null,
        content blob
    )
    """

const StageInsert: str = """
    insert into incoming(label, kib, content) values (normtext(?1), ?2, ?3)
    """

const StageCompare: str = """
    select count(*) from incoming a
    join incoming b on a.id < b.id and a.label = b.label
    """

struct Footprint {
    rows: int
    empty: int
    bytes: i64
    pairs: ?i64
}

Stage(db: &sqlite.Db, a: &Arena, io: Io, all: []notes.NoteIn): sqlite.Error!void {
    try db.SetBusyTimeout(io, 500)
    try db.Exec(io, StageSchema)
    try db.Begin(io)
    onerr db.Rollback(io.NoCancel()) else {}
    var insert := try db.Prepare(a, io, StageInsert)
    defer insert.Close()
    for i in 0..all.Len() {
        note := &all[i]
        if i > 0 {
            insert.Reset()
            insert.ClearBindings()
        }
        try insert.BindText(1, note.title)
        try insert.BindFloat(2, Cast[f64](note.body.Len()) / 1024.0)
        if note.body.Len() == 0 {
            try insert.BindNull(3)
        } else {
            try insert.BindBlob(3, note.body.AsBytes())
        }
        if try insert.Step(io) { fail sqlite.Misuse }
        if db.LastInsertRowId() != Cast[i64](i) + 1 { fail sqlite.Misuse }
    }
    try db.Commit(io)
}

Typed(st: &sqlite.Stmt, col: int, kind: sqlite.ValueKind): bool {
    return st.ColumnType(col) == kind
}

// A blob is borrowed from the current row. Compare it before stepping or
// releasing the statement, retaining only the number of bytes.
InspectRows(db: &sqlite.Db, a: &Arena, io: Io, all: []notes.NoteIn): sqlite.Error!Footprint {
    var st := try db.Prepare(a, io, "select kib, content from incoming order by id")
    defer st.Close()
    if st.ColumnCount() != 2 || st.ColumnName(0) != "kib" || st.ColumnName(1) != "content" {
        fail sqlite.Misuse
    }
    var result := Footprint(pairs: none, ..zero)
    for try st.Step(io) {
        if result.rows == all.Len() || !Typed(&st, 0, sqlite.ValueKind.Float) {
            fail sqlite.Misuse
        }
        body := all[result.rows].body.AsBytes()
        if st.Float(0) != Cast[f64](body.Len()) / 1024.0 { fail sqlite.Misuse }
        if st.IsNull(1) {
            if !Typed(&st, 1, sqlite.ValueKind.Null) || body.Len() != 0 { fail sqlite.Misuse }
            result.empty += 1
        } else {
            if !Typed(&st, 1, sqlite.ValueKind.Blob) { fail sqlite.Misuse }
            blob := st.Blob(1)
            if blob.Len() != body.Len() { fail sqlite.Misuse }
            for j in 0..blob.Len() {
                if blob[j] != body[j] { fail sqlite.Misuse }
            }
            result.bytes += Cast[i64](blob.Len())
        }
        result.rows += 1
    }
    if result.rows != all.Len() { fail sqlite.Misuse }
    return result
}

CompareTitles(reader: &sqlite.Db, a: &Arena, io: Io, steps: i64): sqlite.Error!?i64 {
    var st := try reader.Prepare(a, io, StageCompare)
    defer st.Close()
    // Simulated time is stationary inside a step. SQLite's instruction
    // count provides a deterministic bound even for an expensive join.
    reader.SetStepLimit(steps)
    row := st.Step(io) else e {
        match e {
            sqlite.Interrupted { return none }
            _ { fail e }
        }
    }
    if !row || !Typed(&st, 0, sqlite.ValueKind.Int) { fail sqlite.Misuse }
    return some(st.Int(0))
}

Analyze(sys: &System, a: &Arena, all: []notes.NoteIn, steps: i64): sqlite.Error!Footprint {
    _ = cext.Register() else fail sqlite.Misuse
    var world := try sim.Sim.New(a, 71)
    defer world.Free()
    io := world.Io()
    var options: sqlite.WalOptions = sqlite.DefaultWalOptions
    options.readers = 1
    pool := try sqlite.WalPool.Open(sys.heap, a, io, "preview.db", &options)
    defer pool.Close()
    {
        writer := try pool.Writer(io)
        defer writer.Release()
        try Stage(writer.Db(), a, io, all)
    }
    var pairs: ?i64 = none
    {
        limited := try pool.Reader(io)
        defer limited.Release()
        pairs = try CompareTitles(limited.Db(), a, io, steps)
    }
    // A fresh checkout of the sole reader must not retain the earlier
    // comparison's step limit. Roll back this read-only snapshot promptly.
    reader := try pool.Reader(io)
    defer reader.Release()
    db := reader.Db()
    try db.Begin(io)
    var result := try InspectRows(db, a, io, all)
    try db.Rollback(io)
    result.pairs = pairs
    return result
}

Preview(sys: &System, a: &Arena, all: []notes.NoteIn, steps: i64): WriteError!int {
    result := Analyze(sys, a, all, steps) else e {
        try sys.PrintErr("notes: preview failed: {e}\n", (e))
        return Failed
    }
    try sys.Print(
        "notes {n} body bytes {size} empty {empty}\n",
        (n: result.rows, size: result.bytes, empty: result.empty),
    )
    if count := result.pairs {
        try sys.Print("colliding pairs {count}\n", (count))
        return 0
    }
    try sys.PrintErr("notes: title comparison reached its step limit\n")
    return Failed
}
