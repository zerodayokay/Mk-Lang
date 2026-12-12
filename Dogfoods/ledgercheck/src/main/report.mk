// Why: a report must be reproducible even if the CSV encoding or read
// size changes. A rejected transfer must not produce a partial statement.
// What: Summary, Statement, Receipt, CheckDigest and the report formats.
// How: after Finish, iterate fixed-size tables in currency and account
// order. Hashing took place only on accepted pairs.

import std.csv
import std.encoding
import std.json

type OutputError = OutOfMemory | WriteError

struct CurrencySummary {
    export currency: str
    export transfers: int
    export urgent: int
    export cents: i64
    export largest: i64
}

struct AuditReceipt {
    export format: int
    export transfers: int
    export active_accounts: int
    export digest: str
    export currencies: []CurrencySummary
}

gen json.Codec(CurrencySummary)
gen json.Codec(AuditReceipt)

Journal.Digest(&self, a: &Arena): OutOfMemory!str from a {
    sum := self.digest.Sum()
    return try encoding.HexEncode(a, &sum)
}

// Include a zero bucket for a currency with no entries. Consumers can
// compare receipts without guessing which absent keys mean zero.
Receipt(w: mut Writer, a: &Arena, journal: &Journal): OutputError!void {
    var summaries := [CurrencySummary(currency: "", transfers: 0, urgent: 0, cents: 0, largest: 0); CurrencyCount]
    for i in 0..CurrencyCount {
        row := journal.totals[i]
        summaries[i] = CurrencySummary(
            currency: CurrencyName(i),
            transfers: row.transfers,
            urgent: row.urgent,
            cents: row.volume,
            largest: row.largest,
        )
    }
    receipt := AuditReceipt(
        format: 1,
        transfers: journal.count,
        active_accounts: journal.active,
        digest: try journal.Digest(a),
        currencies: summaries[..],
    )
    try receipt.FormatJson(w)
    try w.Str("\n")
}

Summary(w: mut Writer, a: &Arena, journal: &Journal): OutputError!void {
    digest := try journal.Digest(a)
    try Print(w, "transfers={n} accounts={active}\n", (n: journal.count, active: journal.active))
    for code in 0..CurrencyCount {
        t := journal.totals[code]
        if t.transfers == 0 {
            continue
        }
        try Print(w, "{name} transfers={n} urgent={rush} cents={sum} largest={hi}\n", (
            name: CurrencyName(code),
            n: t.transfers,
            rush: t.urgent,
            sum: t.volume,
            hi: t.largest,
        ))
    }
    try Print(w, "sha256={digest}\n", (digest))
}

// A CSV balance is a signed integer, all other fields are canonical
// numbers or names from the small identifier grammar. Memo text never
// becomes a cell in this report.
BalanceRow(w: mut Writer, a: &Arena, code: int, id: int, balance: &Balance): OutputError!void {
    values := [
        CurrencyName(code),
        try a.Fmt("AC{id:03}", (id)),
        try a.Fmt("{n}", (n: balance.postings)),
        try a.Fmt("{n}", (n: balance.sent)),
        try a.Fmt("{n}", (n: balance.received)),
        try a.Fmt("{n}", (n: balance.Net())),
        try a.Fmt("{n}", (n: balance.last_reference)),
    ]
    try csv.WriteRecord(w, &values, &csv.DefaultOptions)
}

Statement(w: mut Writer, a: &Arena, journal: &Journal, selected: ?int): OutputError!void {
    var row := try a.Sub()
    defer row.Free()
    columns := ["currency", "account", "postings", "sent", "received", "net", "last_reference"]
    try csv.WriteRecord(w, &columns, &csv.DefaultOptions)
    for code in 0..CurrencyCount {
        if only := selected {
            if only != code {
                continue
            }
        }
        for id in 0..AccountsPerCurrency {
            cell := journal.cells[CellIndex(code, id)]
            if cell.postings == 0 {
                continue
            }
            try BalanceRow(w, &row, code, id, &cell)
            row.Reset()
        }
    }
}

// A mismatch means that two reconciled journals describe different
// ordered transfers. An invalid digest on the command line is a usage
// error. The digest itself is public and carries no authentication.
DigestBytes(a: &Arena, text: str): OutOfMemory!?[32]u8 {
    if text.Len() != 64 {
        return none
    }
    bytes := encoding.HexDecode(a, text) else err {
        match err {
            OutOfMemory { fail OutOfMemory }
            _ { return none }
        }
    }
    var out: [32]u8 = [0; 32]
    (mut out[..]).CopyFrom(bytes)
    return some(out)
}

CheckDigest(w: mut Writer, journal: &Journal, expected: &[32]u8): WriteError!int {
    actual := journal.digest.Sum()
    if !SameDigest(expected, &actual) {
        try w.Str("different\n")
        return 1
    }
    try w.Str("match\n")
    return 0
}
