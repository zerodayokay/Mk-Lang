// Why: input identity must survive retries with different UTC offsets
// and amount spellings. A rejected row should identify the physical line.
//
// What: validation and conversion from a bank CSV record to a Transfer.
//
// How: validate UTF-8 and fields before touching the database. Borrow the
// current record and allocate only its canonical amount in row storage.

import std.ascii
import std.csv
import std.time

const Heading = ["id", "posted_at", "from", "to", "currency", "amount", "memo"]

error Rejected(line: i64, reason: str)

Next(rows: mut csv.Records): Rejected|ReadError!?csv.Record from rows {
    return rows.Next() else e {
        match e {
            csv.Quote(line, ..) { fail Rejected(line, reason: "invalid CSV quoting") }
            csv.TooLarge(line) { fail Rejected(
                line,
                reason: "too many fields or oversized CSV record",
            ) }
            _ { fail ReadError }
        }
    }
}

Field(row: &csv.Record, index: int): Rejected!str from row {
    return row.Field(index) else fail Rejected(line: row.Line(), reason: "invalid UTF-8")
}

Header(row: &csv.Record): Rejected!void {
    if row.Len() != Heading.Len() { fail Rejected(line: row.Line(), reason: "wrong CSV header") }
    for i in 0..Heading.Len() {
        if (try Field(row, i)) != Heading[i] {
            fail Rejected(line: row.Line(), reason: "wrong CSV header")
        }
    }
}

ValidKey(s: str): bool {
    if s.Len() == 0 || s.Len() > 64 { return false }
    for i, b in s.AsBytes() {
        if ascii.IsAlpha(b) || ascii.IsDigit(b) { continue }
        if i == 0 || (b != b'_' && b != b'-' && b != b'.' && b != b':') { return false }
    }
    return true
}

// JSON strings escape tabs and line endings. NUL is excluded so the
// database and external tools cannot disagree about the end of a memo.
ValidMemo(s: str, max: int): bool {
    if s.Len() > max { return false }
    for b in s.AsBytes() {
        if b == 0 { return false }
    }
    return true
}

// std.time accepts fractions beyond nanoseconds. Transfers retain every
// input digit, so reject a precision that Time cannot represent.
Posted(s: str, line: i64): Rejected!i64 {
    b := s.AsBytes()
    if b.Len() > 19 && b[19] == b'.' {
        var i := 20
        for i < b.Len() && ascii.IsDigit(b[i]) { i += 1 }
        if i > 29 { fail Rejected(line, reason: "timestamp exceeds nanosecond precision") }
    }
    instant := time.ParseRfc3339(s) else fail Rejected(line, reason: "invalid RFC 3339 timestamp")
    return instant.UnixNanos()
}

Decode(
    a: &Arena,
    row: &csv.Record,
    cfg: &Settings,
): Rejected|OutOfMemory!Transfer from a, row, cfg {
    line := row.Line()
    if row.Len() != Heading.Len() { fail Rejected(line, reason: "expected seven fields") }
    id := try Field(row, 0)
    if !ValidKey(id) { fail Rejected(line, reason: "invalid transfer id") }
    posted_ns := try Posted(try Field(row, 1), line)
    payer := try Field(row, 2)
    payee := try Field(row, 3)
    if !ValidKey(payer) || !ValidKey(payee) { fail Rejected(line, reason: "invalid account") }
    if payer == payee { fail Rejected(line, reason: "accounts must differ") }
    currency := try Field(row, 4)
    slot := Currency(currency) else fail Rejected(line, reason: "unsupported currency")
    amount := try Quantize(try Field(row, 5), Places[slot], cfg.rounding, line)
    memo := try Field(row, 6)
    if !ValidMemo(
        memo,
        cfg.max_memo,
    ) {
        fail Rejected(line, reason: "memo too long or contains NUL")
    }
    var buf: [21]u8 = Zero()
    original := try a.Dup(Canonical(amount.original, mut buf))
    rule := if amount.rounded { cfg.rounding } else { "exact" }
    return Transfer(
        id,
        posted_ns,
        payer,
        payee,
        currency,
        original,
        units: amount.units,
        rule,
        memo,
    )
}
