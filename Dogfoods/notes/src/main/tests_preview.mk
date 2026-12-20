// Why: one conflict group of three notes contains three pairs, and an
// empty body after a blob must not retain the previous binding.
// What: in-memory staging with case and spacing variations, non-ASCII
// data, a null body and a distinct title.
// How: verify the byte count, pair count and clean start of another run.

import src.notes

test "note preview counts pairs and forgets previous bindings and batches" (sys: &System) {
    rows := [
        notes.NoteIn(title: "  North   Road ", body: "abc", tags: none),
        notes.NoteIn(title: "north road", body: "", tags: none),
        notes.NoteIn(title: "NORTH ROAD", body: "é", tags: none),
        notes.NoteIn(title: "south road", body: "r", tags: none),
    ]
    result := try Analyze(sys, sys.arena, &rows, 1000000)
    Assert(result.rows == 4 && result.bytes == 6 && result.empty == 1)
    Assert(result.pairs.Must() == 3)
    empty := try Analyze(sys, sys.arena, rows[..0], 1000000)
    Assert(empty.rows == 0 && empty.bytes == 0 && empty.empty == 0)
    Assert(empty.pairs.Must() == 0)
}
