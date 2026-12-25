// Why: reports should read naturally in the user's locale. A downstream
// consumer needs the same bytes after reimport in any locale.
// What: account statements, audit receipts and deterministic JSON Lines.
// How: use the Intl decimal path for display. Export UTC and fixed-scale
// strings without floating-point conversion. Reset storage after each row.

import intl
import intl.locale
import intl.number
import sql
import sqlite
import std.decimal
import std.json
import std.time

struct Balance {
    export currency: str
    export account: str
    export units: i64
}

gen sql.SQLiteRow(Balance, sqlite.Stmt, sqlite.ColumnValue)

const Accounts = "SELECT currency,account,SUM(delta) AS units FROM posting GROUP BY currency,account ORDER BY currency,account"

Output(a: &Arena, io: Io, db: &sqlite.Db, cfg: &Settings, mode: str, out: mut Writer): Error!void {
    match mode {
        "statement" { try Statement(a, io, db, cfg.locale, out) }
        "balances" { try Sheet(a, io, db, out) }
        "export" { try Export(a, io, db, out) }
        "audit" {
            totals := try Audit(a, io, db)
            try Print(
                out,
                "verified {n} transfers and {p} postings\n",
                (n: totals.count, p: 2 * totals.count),
            )
            for i in 0..Currencies.Len() {
                if totals.units[i] != 0 {
                    total := decimal.New(totals.units[i], Places[i]).Must()
                    try Print(out, "{code} {total} each side\n", (code: Currencies[i]))
                }
            }
        }
        _ { fail UsageError }
    }
}

Statement(a: &Arena, io: Io, db: &sqlite.Db, tag: str, out: mut Writer): Error!void {
    provider := intl.BakedFull()
    res := locale.LookupMatcher(a, &provider, &[tag], "en") else e {
        match e {
            OutOfMemory { fail OutOfMemory }
            _ { fail UsageError }
        }
    }
    var q := try db.PrepareStrict(a, io, Accounts)
    defer q.Close()
    var row := try a.Sub()
    defer row.Free()
    try Print(out, "balances ({tag})\n")
    for b := try ReadBalance(&row, io, mut q) {
        i := Currency(b.currency).Must()
        var opts := number.NumberOptions.Default()
        opts.style = .Currency
        opts.currency = Currencies[i]
        opts.use_frac_digits = true
        opts.min_frac_digits = Places[i]
        opts.max_frac_digits = Places[i]
        nf := number.NumberFormat.New(&provider, &res, opts)
        var value := number.DecVal.FromI64(b.units)
        value.ScalePow10(-Places[i])
        shown := try nf.FormatDecimal(&row, value)
        try Print(out, "{b.currency} {b.account}  {shown}\n")
        row.Reset()
    }
}

Transfer.WriteJson(&self, out: mut Writer): WriteError!void {
    i := Currency(self.currency).Must()
    amount := decimal.New(self.units, Places[i]).Must()
    instant := time.FromUnix(0, self.posted_ns)
    try {
        out.Str("{\"id\":")
        json.WriteStr(out, self.id)
        Print(out, ",\"posted_at\":\"{instant}\",\"from\":")
        json.WriteStr(out, self.payer)
        out.Str(",\"to\":")
        json.WriteStr(out, self.payee)
        out.Str(",\"currency\":")
        json.WriteStr(out, self.currency)
        Print(out, ",\"amount\":\"{amount}\",\"original\":")
        json.WriteStr(out, self.original)
        out.Str(",\"rounding\":")
        json.WriteStr(out, self.rule)
        out.Str(",\"memo\":")
        json.WriteStr(out, self.memo)
        out.Str("}\n")
    }
}

Export(a: &Arena, io: Io, db: &sqlite.Db, out: mut Writer): Error!void {
    var q := try db.PrepareStrict(a, io, Ordered)
    defer q.Close()
    var row := try a.Sub()
    defer row.Free()
    for item := try ReadTransfer(&row, io, mut q) {
        try item.Check()
        try item.WriteJson(out)
        row.Reset()
    }
}
