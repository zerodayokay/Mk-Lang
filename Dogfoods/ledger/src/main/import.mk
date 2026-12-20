// Why: a malformed last row must not commit a partial file. Reimporting
// an earlier file should neither double count nor silently accept edits.
//
// What: one-pass validation, duplicate detection and staging.
//
// How: the caller begins and finishes the transaction. Look up each id in
// the primary key, read the old row for exact comparison, and use the
// same pair of statements throughout. Reset row storage after each item.

import std.csv
import std.fs
import sqlite

struct Receipt {
    read: int
    added: int
    repeated: int
    rounded: int
}

Receipt.Write(&self, out: mut Writer): WriteError!void {
    try Print(out, "read {n}, added {a}, duplicates {d}, rounded {r}\n",
        (n: self.read, a: self.added, d: self.repeated, r: self.rounded))
}

ConfigureWriter(a: &Arena, io: Io, db: &sqlite.Db): StorageError!void {
    try db.EnableWal(io, sqlite.SyncMode.Full)
    try db.Exec(io, "PRAGMA cache_size=-512")
    _ = try MigrateSQLite(a, io, db, &Schema)
}

// During rehearsal the input is still a real file. Its Io need not
// belong to the simulated database world.
StageFile(
    a: &Arena, io: Io, db: &sqlite.Db, source: Io, file: mut fs.File,
    cfg: &Settings, cut: int,
): Error!Receipt {
    var work := try a.Sub()
    defer work.Free()
    buf := try work.BytesUninit(8192)
    var input := file.Reader(source, buf)
    return try Stage(&work, io, db, mut input, cfg, cut)
}

Stage(
    a: &Arena, io: Io, db: &sqlite.Db, input: mut Reader,
    cfg: &Settings, cut: int,
): Error!Receipt {
    if db.IsAutocommit() { fail Damaged(reason: "missing import transaction") }
    buf := try a.BytesUninit(8192)
    var opts := csv.DefaultOptions
    opts.field_bytes = 2048
    opts.record_fields = Heading.Len()
    var records := csv.Records.New(input, buf, &opts)
    header := try Next(mut records) else fail Rejected(line: 1, reason: "missing CSV header")
    try Header(&header)
    var totals := try LoadTurnover(a, io, db)
    var lookup := try db.PrepareStrict(a, io, Lookup)
    defer lookup.Close()
    var insert := try db.PrepareStrict(a, io, Insert)
    defer insert.Close()
    var row := try a.Sub()
    defer row.Free()
    var receipt: Receipt = Zero()
    for record := try Next(mut records) {
        line := record.Line()
        if receipt.read >= cfg.max_rows { fail Rejected(line, reason: "input row limit") }
        item := try Decode(&row, &record, cfg)
        if try Seen(&row, io, mut lookup, &item, line) {
            receipt.repeated += 1
        } else {
            try totals.Add(item.currency, item.units, line)
            try Save(io, db, mut insert, &item)
            receipt.added += 1
            if item.rule != "exact" { receipt.rounded += 1 }
        }
        row.Reset()
        receipt.read += 1
        if cut != 0 && receipt.read == cut { return receipt }
    }
    if cut != 0 { fail DrillFailed(reason: "cut lies beyond the last record") }
    return receipt
}
