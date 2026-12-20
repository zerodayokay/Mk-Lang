// Why: migration failure can occur after DDL succeeds. The application
// must be able to retry without losing the prior version.
// What: allocation refusal while adding and verifying the search index.
// How: fail every arena backing request, both once and persistently.
// SQLite's own C allocations are separate from this allocator.

import std.mem
import sqlite

test "SQLite offline allocation failures keep the prior schema and allow retry" (sys: &System) {
    a := sys.arena
    io := sys.io
    for persistent in [false, true] {
        var reached := false
        for at in 1..32 {
            db := try sqlite.Open(a, io, ":memory:")
            defer db.Close()
            Assert((try MigrateSQLite(a, io, &db, Plan[..1])) == 1)
            try Add(a, io, &db, "x", 500, "repair")
            counted := mem.Counting.New(sys.heap.Alloc())
            failer := if persistent { mem.Failing.NewFrom(counted.Alloc(), at) } else {
                mem.Failing.New(counted.Alloc(), at)
            }
            var scratch := try Arena.NewIn(failer.Alloc())
            match MigrateSQLite(&scratch, io, &db, &Plan) {
                ok(n) {
                    Assert(n == 1 && failer.Failed() == 0)
                    reached = true
                }
                err(e) { match e {
                    OutOfMemory { Assert(failer.Failed() > 0) }
                    _ { Assert(false) }
                } }
            }
            scratch.Free()
            Assert(counted.Bytes() == 0 && counted.Live() == 0)
            Assert(db.IsAutocommit())
            if !reached {
                Assert((try Rows(a, io, &db, "SELECT count(*) FROM mk_migrations")) == 1)
                Assert((try Rows(
                    a,
                    io,
                    &db,
                    "SELECT count(*) FROM sqlite_schema WHERE name='expense_fts'",
                )) == 0)
                Assert((try MigrateSQLite(a, io, &db, &Plan)) == 1)
            }
            Assert((try Report(a, io, &db, "repair")) == "x\t500\trepair\n")
            if reached {
                Assert(at >= 4)
                try sys.Print("migration points={n} persistent={persistent} peak={peak}\n",
                    (n: at - 1, persistent, peak: counted.Peak()))
                break
            }
        }
        Assert(reached)
    }
}
