// Why: a plausible receipt can conceal an incorrect account, a database
// edit or a report that rounded the stored amount a second time.
// What: checks for balance ordering, discrepancies, restart and drift.
// How: compare independent amounts and force changes below the importer.

import sqlite
import sql
import std.fs
import std.sim

const Closing = "currency,account,balance\nUSD,bank,-1.00\nUSD,rent,1.00\n"

test "Ledger exact closing sheet, missing zero, excess and unsorted keys" (sys: &System) {
    a := sys.arena
    io := sys.io
    db := try sqlite.Open(a, io, ":memory:")
    defer db.Close()
    try ConfigureWriter(a, io, &db)
    var cfg := Settings.Default()
    cfg.rounding = "half_even"
    _ = try Load(a, io, &db, TwoRows, &cfg)
    var t := Text.New(a)
    {
        var w := t.Writer()
        try Sheet(a, io, &db, mut w)
    }
    Assert(t.Str() == Closing)
    t.Clear()
    {
        var w := t.Writer()
        var input := Reader.Of(Closing.AsBytes())
        Assert((try Reconcile(a, io, &db, mut input, mut w)) == 0)
    }
    Assert(t.Str() == "matched 2 balances\n")
    t.Clear()
    {
        var w := t.Writer()
        var input := Reader.Of(b"currency,account,balance\nEUR,savings,0\nUSD,rent,0.99\nUSD,tax,2\n")
        Assert((try Reconcile(a, io, &db, mut input, mut w)) == 4)
    }
    Assert(t.Str() == """
        EUR savings  missing, expected 0.00
        USD bank  unexpected -1.00
        USD rent  expected 0.99, found 1.00
        USD tax  missing, expected 2.00
        """)
    for input in [
        "currency,account,balance\nUSD,rent,1\nUSD,bank,-1\n",
        "currency,account,balance\nUSD,bank,-1\nUSD,bank,-1\n",
        "currency,account,balance\nUSD,bank,-0.999\n",
        "currency,account,balance\nEUR,a,0\nJPY,z,1\nGEL,z,1\n",
        "currency,account\nUSD,bank\n",
    ] {
        var w := t.Writer()
        var r := Reader.Of(input.AsBytes())
        match Reconcile(a, io, &db, mut r, mut w) {
            ok(_) { Assert(false) }
            err(e) { match e {
                Rejected(..) {}
                _ { Assert(false) }
            } }
        }
    }
}

test "Ledger audit detects damaged amounts, missing postings and migration drift" (sys: &System) {
    a := sys.arena
    io := sys.io
    db := try sqlite.Open(a, io, ":memory:")
    defer db.Close()
    try ConfigureWriter(a, io, &db)
    var cfg := Settings.Default()
    cfg.rounding = "half_even"
    _ = try Load(a, io, &db, TwoRows, &cfg)
    for edit in [
        "UPDATE transfer SET units=units+1 WHERE id='A'",
        "UPDATE transfer SET original='0.200' WHERE id='B'",
        "UPDATE transfer SET rule='half_even' WHERE id='B'",
        "UPDATE transfer SET memo=printf('%03000d',0) WHERE id='B'",
        "DROP VIEW posting; CREATE VIEW posting AS SELECT currency, payer AS account, -units AS delta FROM transfer",
    ] {
        try db.Begin(io)
        defer db.RollbackOpen()
        try db.Exec(io, edit)
        match Audit(a, io, &db) {
            ok(_) { Assert(false) }
            err(e) { match e {
                Damaged(..) {}
                _ { Assert(false) }
            } }
        }
    }
    Assert((try Audit(a, io, &db)).count == 2)
    try db.Exec(io, "UPDATE mk_migrations SET digest=zeroblob(32) WHERE version=2")
    match CheckVersion(a, io, &db) {
        ok(_) { Assert(false) }
        err(e) { match e {
            sql.Conflict(index, ..) { Assert(index == 1) }
            _ { Assert(false) }
        } }
    }
}

test "Ledger power loss after each row and replay through a separate file handle" (sys: &System) {
    var cfg := Settings.Default()
    cfg.rounding = "half_even"
    a := sys.arena
    var sources := try sim.Sim.New(a, 17)
    defer sources.Free()
    file := "sheet.csv"
    try fs.WriteAll(sources.Io(), file, TwoRows.AsBytes())
    for cut in 1..3 {
        var disk := try sim.Sim.New(a, Trunc[u64](cut))
        defer disk.Free()
        io := try Interrupt(a, mut disk, sources.Io(), file, &cfg, cut)
        added := try Replay(a, io, sources.Io(), file, &cfg, 0)
        Assert(added.added == 2 && added.rounded == 1)
        again := try Replay(a, disk.Restart(), sources.Io(), file, &cfg, 2)
        Assert(again.repeated == 2 && again.added == 0)
    }
}
