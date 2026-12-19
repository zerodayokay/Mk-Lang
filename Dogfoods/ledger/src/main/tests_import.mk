// Why: a retry may spell the same instant or amount differently. It may
// also change a source amount without changing the rounded balance.
//
// What: exact identity, time limits, conflict handling and import rollback.
//
// How: feed the real CSV reader, the bound statements and the audit path
// with the same in-memory database. Check earlier records after each error.

import sqlite

const Columns = "id,posted_at,from,to,currency,amount,memo\n"
const TwoRows = """
    id,posted_at,from,to,currency,amount,memo
    A,1969-12-31T23:59:59.999999999Z,bank,rent,USD,1.205,"first
    month"
    B,2024-03-01T00:00:00+02:00,rent,bank,USD,0.20,change
    """

Load(a: &Arena, io: Io, db: &sqlite.Db, csv: str, cfg: &Settings): Error!Receipt {
    var r := Reader.Of(csv.AsBytes())
    try db.BeginImmediate(io)
    onerr db.RollbackOpen()
    receipt := try Stage(a, io, db, mut r, cfg, 0)
    try db.Commit(io)
    return receipt
}

Failure(a: &Arena, io: Io, db: &sqlite.Db, text: str, cfg: &Settings, want: i64): Error!void {
    match Load(a, io, db, text, cfg) {
        ok(_) { Assert(false) }
        err(e) { match e {
            Rejected(line, ..) { Assert(line == want) }
            _ { Assert(false) }
        } }
    }
    Assert(db.IsAutocommit())
}

test "Ledger normalized identity preserves subunit input and checks each rounding rule" (sys: &System) {
    a := sys.arena
    io := sys.io
    db := try sqlite.Open(a, io, ":memory:")
    defer db.Close()
    try ConfigureWriter(a, io, &db)
    var cfg := Settings.Default()
    try Failure(a, io, &db, TwoRows, &cfg, 2)
    cfg.rounding = "half_even"
    receipt := try Load(a, io, &db, TwoRows, &cfg)
    Assert(receipt.added == 2 && receipt.rounded == 1 && receipt.repeated == 0)
    repeat := """
        id,posted_at,from,to,currency,amount,memo
        B,2024-02-29T22:00:00Z,rent,bank,USD,0.2000,change
        A,1970-01-01T00:59:59.999999999+01:00,bank,rent,USD,1.2050,"first
        month"
        """
    second := try Load(a, io, &db, repeat, &cfg)
    Assert(second.added == 0 && second.repeated == 2 && second.rounded == 0)
    changed := """
        id,posted_at,from,to,currency,amount,memo
        C,2024-02-29T22:00:00Z,bank,shop,JPY,5,first
        A,1969-12-31T23:59:59.999999999Z,bank,rent,USD,1.204,"first
        month"
        """
    try Failure(a, io, &db, changed, &cfg, 3)
    cfg.rounding = "half_away"
    try Failure(a, io, &db, TwoRows, &cfg, 2)
    Assert((try Quantize("1.205", 2, cfg.rounding, 1)).units == 121)
    Assert((try Quantize("1.215", 2, "half_even", 1)).units == 122)
    totals := try Audit(a, io, &db)
    Assert(totals.count == 2 && totals.units[4] == 140)
}

test "Ledger invalid final row, limits and expired scope leave no partial file" (sys: &System) {
    a := sys.arena
    io := sys.io
    db := try sqlite.Open(a, io, ":memory:")
    defer db.Close()
    try ConfigureWriter(a, io, &db)
    var cfg := Settings.Default()
    cfg.rounding = "half_even"
    cfg.max_rows = 1
    try Failure(a, io, &db, TwoRows, &cfg, 4)
    cfg.max_rows = 10
    cfg.max_memo = 10
    try Failure(a, io, &db, TwoRows, &cfg, 2)
    cfg.max_memo = 32
    for bad in [
        "X,2023-02-29T12:00:00Z,x,y,JPY,1,m",
        "X,2024-02-29T12:00:00.1234567890Z,x,y,JPY,1,m",
        "X,2024-02-29T12:00:00Z,x,x,JPY,1,m",
        "X,2024-02-29T12:00:00Z,x,y,USD,0.004,m",
        "X,2024-02-29T12:00:00Z,x,y,USD,92233720368547759,m",
        "X,2024-02-29T12:00:00Z,x,y,USD,1,m\0tail",
        "X,2024-02-29T12:00:00Z,x,y,USD,1,\"unfinished",
        "X,2024-02-29T12:00:00Z,x,y,USD,1,too,many",
        "X,2024-02-29T12:00:00Z,,y,USD,1,m",
        "X,2024-02-29T12:00:00Z,x,y,ZZZ,1,m",
        "X,2024-02-29T12:00:00Z,x,y,USD,1",
    ] {
        var text := Text.New(a)
        try text.Push(TwoRows)
        try text.Push(bad)
        try Failure(a, io, &db, text.Done(), &cfg, 5)
    }
    try db.BeginImmediate(io)
    defer db.RollbackOpen()
    var r := Reader.Of(TwoRows.AsBytes())
    _ = try Stage(a, io, &db, mut r, &cfg, 1)
    scope expired := io.Scope() {
        expired.Cancel()
        match db.Commit(io) {
            ok(_) { Assert(false) }
            err(e) { match e {
                Canceled {}
                _ { Assert(false) }
            } }
        }
    }
    db.RollbackOpen()
    Assert((try Audit(a, io, &db)).count == 0)
    Assert((try Load(a, io, &db, TwoRows, &cfg)).added == 2)
}

test "Ledger time endpoints, extreme turnover and checked addition" (sys: &System) {
    lo := "1677-09-21T00:12:43.145224192Z"
    hi := "2262-04-11T23:47:16.854775807Z"
    Assert((try Posted(lo, 1)) == -9223372036854775807 - 1)
    Assert((try Posted(hi, 1)) == 9223372036854775807)
    for v in ["1677-09-21T00:12:43.145224191Z", "2262-04-11T23:47:16.854775808Z"] {
        match Posted(v, 1) {
            ok(_) { Assert(false) }
            err(_) {}
        }
    }
    a := sys.arena
    io := sys.io
    db := try sqlite.Open(a, io, ":memory:")
    defer db.Close()
    try ConfigureWriter(a, io, &db)
    cfg := Settings.Default()
    limits := """
        id,posted_at,from,to,currency,amount,memo
        min,1677-09-21T00:12:43.145224192Z,x,y,JPY,9223372036854775807,
        max,2262-04-11T23:47:16.854775807Z,y,x,KWD,9223372036854775.807,
        """
    Assert((try Load(a, io, &db, limits, &cfg)).added == 2)
    extra := """
        id,posted_at,from,to,currency,amount,memo
        x,2024-02-29T12:00:00Z,x,y,JPY,1,m
        """
    try Failure(a, io, &db, extra, &cfg, 2)
    Assert((try Audit(a, io, &db)).count == 2)
    var text := Text.New(a)
    {
        var w := text.Writer()
        try Export(a, io, &db, mut w)
    }
    json := text.Done()
    Assert(json.Has(lo) && json.Has(hi))
    Assert(json.Has("9223372036854775807") && json.Has("9223372036854775.807"))
}
