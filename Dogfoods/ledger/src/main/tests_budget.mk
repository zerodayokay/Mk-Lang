// Why: row views expire on reset. An importer that retains a copy for
// every id can pass a small fixture and fail on an ordinary statement.
// What: import, duplicate lookup and export under allocator pressure.
// How: count arena backing requests separately from the input, database
// pages and output. Refuse each observed request and replay on success.

import std.mem
import std.text
import sqlite

test "Ledger arena refusals release statements and roll back the file" (sys: &System) {
    a := sys.arena
    io := sys.io
    var cfg := Settings.Default()
    cfg.rounding = "half_even"
    for persistent in [false, true] {
        var reached := false
        for at in 1..32 {
            db := try sqlite.Open(a, io, ":memory:")
            defer db.Close()
            try ConfigureWriter(a, io, &db)
            counted := mem.Counting.New(sys.heap.Alloc())
            failer := if persistent { mem.Failing.NewFrom(counted.Alloc(), at) } else {
                mem.Failing.New(counted.Alloc(), at)
            }
            var scratch := try Arena.NewIn(failer.Alloc())
            match Load(&scratch, io, &db, TwoRows, &cfg) {
                ok(done) {
                    Assert(done.added == 2 && failer.Failed() == 0)
                    reached = true
                }
                err(e) { match e {
                    OutOfMemory { Assert(failer.Failed() != 0) }
                    _ { Assert(false) }
                } }
            }
            scratch.Free()
            Assert(db.IsAutocommit())
            Assert(counted.Live() == 0 && counted.Bytes() == 0)
            if !reached {
                Assert((try Audit(a, io, &db)).count == 0)
                Assert((try Load(a, io, &db, TwoRows, &cfg)).added == 2)
            }
            Assert((try Audit(a, io, &db)).count == 2)
            if reached {
                Assert(at > 1)
                try sys.Print("ledger refusals={n} persistent={persistent} peak={peak}\n",
                    (n: at - 1, persistent, peak: counted.Peak()))
                break
            }
        }
        Assert(reached)
    }
}

test "Ledger arena peak stays bounded when a statement grows and replays" (sys: &System) {
    a := sys.arena
    io := sys.io
    cfg := Settings.Default()
    for n in [16, 2048] {
        db := try sqlite.Open(a, io, ":memory:")
        defer db.Close()
        try ConfigureWriter(a, io, &db)
        var source := Text.New(a)
        try source.Push(Columns)
        {
            var w := source.Writer()
            for i in 0..n {
                try Print(mut w, "T-{i},2024-02-29T12:00:00Z,bank,studio,USD,0.01,memo {i}\n", (i))
            }
        }
        file := source.Done()
        counted := mem.Counting.New(sys.heap.Alloc())
        limited := mem.Limit.New(counted.Alloc(), 65536)
        for pass in 0..2 {
            var scratch := try Arena.NewIn(limited.Alloc())
            onerr scratch.Free()
            result := try Load(&scratch, io, &db, file, &cfg)
            Assert(result.read == n && result.repeated == n * pass)
            scratch.Reset()
            totals := try Audit(&scratch, io, &db)
            Assert(totals.units[4] == i64(n) && totals.count == n)
            scratch.Reset()
            var bytes: [32]u8 = Zero()
            var sink := text.Capped.New(mut bytes)
            {
                var writer := sink.Writer()
                try Export(&scratch, io, &db, mut writer)
            }
            Assert(sink.Dropped() > n * 100)
            scratch.Free()
            Assert(counted.Live() == 0 && counted.Bytes() == 0)
        }
        try sys.Print("ledger transfers={n} peak={peak} after cleanup={bytes}\n",
            (n, peak: counted.Peak(), bytes: counted.Bytes()))
    }
}
