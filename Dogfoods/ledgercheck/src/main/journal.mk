// Why: applying the debit before seeing a matching credit makes bad input
// indistinguishable from a valid unbalanced account.
// What: Journal, Balance, Totals and Reconcile.
// How: stage one debit by value, validate both halves, then update two
// cells without fallible operations. A second pass over the fixed table
// checks the per-currency conservation and operation counts.

import std.csv
import std.hash

struct Balance {
    received: i64
    sent: i64
    postings: int
    last_reference: i64
}

Balance.Zero(): Balance {
    return Balance(received: 0, sent: 0, postings: 0, last_reference: 0)
}

Balance.Net(&self): i64 {
    return self.received - self.sent
}

struct Totals {
    transfers: int
    urgent: int
    volume: i64
    largest: i64
}

Totals.Zero(): Totals {
    return Totals(transfers: 0, urgent: 0, volume: 0, largest: 0)
}

view struct Journal {
    pending: ?Entry
    count: int
    active: int
    totals: [CurrencyCount]Totals
    cells: mut []Balance
    digest: hash.Sha256State
}

// The universe of accounts is fixed by the format. No input string is
// retained as a table key and no resize can fail halfway through a pair.
Journal.New(a: &Arena): OutOfMemory!Journal from a {
    cells := try a.Slice[Balance](CurrencyCount * AccountsPerCurrency)
    for i in 0..cells.Len() {
        cells[i] = Balance.Zero()
    }
    var digest := hash.Sha256State.New()
    digest.Bytes("ledgercheck-v1\n".AsBytes())
    return Journal(
        pending: none,
        count: 0,
        active: 0,
        totals: [Totals.Zero(); CurrencyCount],
        cells: cells,
        digest: digest,
    )
}

// Every hashed transfer has the same encoded size. Numbers are little
// endian, accounts are numeric, and the memo has already been normalized.
// Reformatting JSON, compressing details and changing record delimiters
// cannot affect this digest.
PutNumber(buf: mut []u8, n: u64) {
    for i in 0..8 {
        buf[i] = Trunc[u8](n >> (8 * i))
    }
}

HashTransfer(state: mut hash.Sha256State, debit: &Entry, credit: &Entry) {
    var header: [22]u8 = [0; 22]
    PutNumber(mut header[0..8], Cast[u64](credit.reference))
    PutNumber(mut header[8..16], Cast[u64](credit.cents))
    header[16] = Trunc[u8](debit.account)
    header[17] = Trunc[u8](debit.account >> 8)
    header[18] = Trunc[u8](credit.account)
    header[19] = Trunc[u8](credit.account >> 8)
    header[20] = Cast[u8](debit.currency)
    if debit.urgent {
        header[21] = 1
    }
    state.Bytes(&header)
    state.Bytes(&credit.memo)
}

SameDigest(a: &[32]u8, b: &[32]u8): bool {
    for i in 0..32 {
        if a[i] != b[i] {
            return false
        }
    }
    return true
}

CellIndex(currency: int, account: int): int {
    return currency * AccountsPerCurrency + account
}

Journal.Record(mut self, entry: &Entry) {
    index := CellIndex(entry.currency, entry.account)
    var cell := self.cells[index]
    if cell.postings == 0 {
        self.active += 1
    }
    cell.postings += 1
    cell.last_reference = entry.reference
    if entry.cents < 0 {
        cell.sent -= entry.cents
    } else {
        cell.received += entry.cents
    }
    self.cells[index] = cell
}

CheckPair(first: &Entry, second: &Entry): Rejected!void {
    if first.account == second.account {
        fail Rejected(line: second.line, reason: "same account")
    }
    if first.currency != second.currency {
        fail Rejected(line: second.line, reason: "mixed currency")
    }
    if first.cents + second.cents != 0 {
        fail Rejected(line: second.line, reason: "unbalanced")
    }
    if first.urgent != second.urgent {
        fail Rejected(line: second.line, reason: "priority differs")
    }
    if !SameDigest(&first.memo, &second.memo) {
        fail Rejected(line: second.line, reason: "memo differs")
    }
}

// At most one million transfers of at most one billion cents are
// accepted. Every running sum is at most 10^15 in magnitude. The count
// also bounds the next sequence and reference before computing them.
Journal.Accept(mut self, entry: Entry): Rejected!void {
    if self.count >= TransferLimit {
        fail Rejected(line: entry.line, reason: "transfer limit")
    }
    reference := i64(self.count) + 1
    if entry.reference != reference {
        fail Rejected(line: entry.line, reason: "reference")
    }
    if first := self.pending {
        if entry.sequence != 2 * reference {
            fail Rejected(line: entry.line, reason: "sequence")
        }
        try CheckPair(&first, &entry)
        self.Record(&first)
        self.Record(&entry)
        var bucket := self.totals[entry.currency]
        bucket.transfers += 1
        bucket.volume += entry.cents
        if entry.cents > bucket.largest {
            bucket.largest = entry.cents
        }
        if entry.urgent {
            bucket.urgent += 1
        }
        self.totals[entry.currency] = bucket
        self.count += 1
        self.pending = none
        HashTransfer(mut self.digest, &first, &entry)
        return
    }
    if entry.sequence != 2 * reference - 1 {
        fail Rejected(line: entry.line, reason: "sequence")
    }
    if entry.cents >= 0 {
        fail Rejected(line: entry.line, reason: "expected debit")
    }
    self.pending = some(entry)
}

Journal.Finish(&self): Rejected!void {
    if debit := self.pending {
        fail Rejected(line: debit.line, reason: "missing credit")
    }
    var transfers := 0
    var active := 0
    for code in 0..CurrencyCount {
        var sent: i64 = 0
        var received: i64 = 0
        var postings := 0
        for id in 0..AccountsPerCurrency {
            cell := self.cells[CellIndex(code, id)]
            sent += cell.sent
            received += cell.received
            postings += cell.postings
            if cell.postings != 0 {
                active += 1
            }
        }
        bucket := self.totals[code]
        Assert(sent == bucket.volume)
        Assert(received == sent)
        Assert(postings == 2 * bucket.transfers)
        transfers += bucket.transfers
    }
    Assert(transfers == self.count && active == self.active)
}

NextRecord(rows: mut csv.Records): InputError!?csv.Record from rows {
    return rows.Next() else err {
        match err {
            csv.Quote(line, column: _) { fail Rejected(line: line, reason: "csv quote") }
            csv.TooLarge(line) { fail Rejected(line: line, reason: "record limit") }
            _ { fail ReadError }
        }
    }
}

// Keep the CSV lookahead and account table alive for the stream, while
// all metadata allocations die at the end of one record. Scratch never
// owns state involved in the next read.
Reconcile(a: &Arena, reader: mut Reader): InputError!Journal from a {
    var journal := try Journal.New(a)
    var scratch := try a.Sub()
    defer scratch.Free()
    buf := try a.Slice[u8](FieldBudget * 2)
    var options := csv.DefaultOptions
    options.field_bytes = FieldBudget
    options.record_fields = Heading.Len()
    var rows := csv.Records.New(reader, buf, &options)
    header := try NextRecord(mut rows) else {
        fail Rejected(line: 1, reason: "missing header")
    }
    try Header(&header)
    for {
        row := try NextRecord(mut rows) else {
            break
        }
        entry := try DecodeEntry(&scratch, &row)
        try journal.Accept(entry)
        scratch.Reset()
    }
    try journal.Finish()
    return journal
}
