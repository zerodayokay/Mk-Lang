// Why: even balanced postings may credit the wrong account. Compare them
// with an independent closing balance for every account and currency.
//
// What: a portable balance sheet and a streaming comparison in key order.
//
// How: merge an ordered query with an ordered CSV file. Retain one SQL
// row and the previous CSV key. A missing account differs from a zero.

import sqlite
import std.csv
import std.decimal

ReadBalance(a: &Arena, io: Io, q: mut sqlite.Stmt): StorageError!?Balance from a {
    match try q.StepRow(io, a, 67) {
        .Done { return none }
        .TooLarge(..) { fail Damaged(reason: "oversized account") }
        .Row(cols, ..) {
            b := try Balance.FromSQLite(&q, cols)
            if !ValidKey(b.account) || Currency(b.currency).IsNone() {
                fail Damaged(reason: "invalid account key")
            }
            return some(b)
        }
    }
}

Balance.Value(&self): decimal.Decimal {
    return decimal.New(self.units, Places[Currency(self.currency).Must()]).Must()
}

Sheet(a: &Arena, io: Io, db: &sqlite.Db, out: mut Writer): Error!void {
    var q := try db.PrepareStrict(a, io, Accounts)
    defer q.Close()
    var row := try a.Sub()
    defer row.Free()
    try out.Str("currency,account,balance\n")
    for b := try ReadBalance(&row, io, mut q) {
        // The key alphabet excludes commas, newlines and quotes.
        try Print(out, "{b.currency},{b.account},{v}\n", (b, v: b.Value()))
        row.Reset()
    }
}

struct LastKey {
    currency: int
    len: int
    bytes: [64]u8
}

LastKey.Accept(mut self, slot: int, account: str, line: i64): Rejected!void {
    if self.len != 0 {
        previous := str.From(self.bytes[..self.len]).Must()
        if slot < self.currency || (slot == self.currency && account <= previous) {
            fail Rejected(
                line,
                reason: "balances must be unique and sorted by currency and account",
            )
        }
    }
    self.len = account.Len()
    self.currency = slot
    (mut self.bytes[..self.len]).CopyFrom(account.AsBytes())
}

Expected(row: &csv.Record, last: mut LastKey): Rejected!Balance from row {
    line := row.Line()
    if row.Len() != 3 { fail Rejected(line, reason: "expected three balance fields") }
    code := try Field(row, 0)
    slot := Currency(code) else fail Rejected(line, reason: "unsupported currency")
    account := try Field(row, 1)
    if !ValidKey(account) { fail Rejected(line, reason: "invalid account") }
    try last.Accept(slot, account, line)
    raw := decimal.Parse(try Field(row, 2)) else fail Rejected(
        line,
        reason: "invalid closing balance",
    )
    amount := raw.Rescale(Places[slot], .Exact) else {
        fail Rejected(line, reason: "balance is outside the currency range or precision")
    }
    return Balance(currency: code, account, units: amount.Coefficient())
}

Balance.Before(&self, other: &Balance): bool {
    if self.currency != other.currency { return self.currency < other.currency }
    return self.account < other.account
}

Balance.Unexpected(&self, out: mut Writer): WriteError!void {
    try Print(
        out,
        "{code} {id}  unexpected {value}\n",
        (code: self.currency, id: self.account, value: self.Value()),
    )
}

Reconcile(a: &Arena, io: Io, db: &sqlite.Db, input: mut Reader, out: mut Writer): Error!int {
    buf := try a.BytesUninit(1024)
    var opts := csv.DefaultOptions
    opts.field_bytes = 64
    opts.record_fields = 3
    var rows := csv.Records.New(input, buf, &opts)
    h := try Next(mut rows) else fail Rejected(line: 1, reason: "missing balance header")
    if h.Len() != 3 || (try Field(&h, 0)) != "currency" ||
        (try Field(&h, 1)) != "account" || (try Field(&h, 2)) != "balance" {
        fail Rejected(line: h.Line(), reason: "wrong balance header")
    }
    var q := try db.PrepareStrict(a, io, Accounts)
    defer q.Close()
    var row := try a.Sub()
    defer row.Free()
    var current := try ReadBalance(&row, io, mut q)
    var last: LastKey = Zero()
    var differences := 0
    var count := 0
    for record := try Next(mut rows) {
        if count == 2 * MaxEntries {
            fail Rejected(
                line: record.Line(),
                reason: "balance count limit",
            )
        }
        want := try Expected(&record, mut last)
        count += 1
        var found := false
        for got := current {
            if want.Before(&got) { break }
            if got.Before(&want) {
                try got.Unexpected(out)
                differences += 1
            } else {
                found = true
                if got.units != want.units {
                    try Print(out, "{got.currency} {got.account}  expected {w}, found {v}\n",
                        (got, w: want.Value(), v: got.Value()))
                    differences += 1
                }
            }
            row.Reset()
            current = try ReadBalance(&row, io, mut q)
            if found { break }
        }
        if !found {
            try Print(
                out,
                "{want.currency} {want.account}  missing, expected {w}\n",
                (want, w: want.Value()),
            )
            differences += 1
        }
    }
    for got := current {
        try got.Unexpected(out)
        differences += 1
        row.Reset()
        current = try ReadBalance(&row, io, mut q)
    }
    if differences == 0 { try Print(out, "matched {count} balances\n") }
    return differences
}
