// Why: shell fixtures cannot reliably put a read boundary in the middle
// of a multibyte memo or an escaped CSV quote.
// What: Demo, Sample, Stress and a deterministic Reader over generated
// pairs of rows.
// How: one pair fits in the reader's staging buffer. The generator and
// the sample exporter use the same transfer plan and different encoders.

import std.compress
import std.csv
import std.encoding
import std.text

const SampleLimit = 100_000

struct Plan {
    source: int
    target: int
    currency: int
    amount: int
    urgent: bool
    reference: int
}

// Exercise the complete account and currency domains. A nonzero
// increment modulo 1000 guarantees distinct source and target accounts.
Demo(i: int): Plan {
    source := (i * 17 + 1) % AccountsPerCurrency
    target := (source + 1 + (i % 997)) % AccountsPerCurrency
    return Plan(
        source: source,
        target: target,
        currency: i % CurrencyCount,
        amount: 100 + (i * 37) % 100003,
        urgent: i % 7 == 0,
        reference: i + 1,
    )
}

Plan.Id(&self, credit: bool): int {
    return if credit { self.target } else { self.source }
}

Plan.Cents(&self, credit: bool): int {
    return if credit { self.amount } else { -self.amount }
}

Plan.Sequence(&self, credit: bool): int {
    return if credit { self.reference * 2 } else { self.reference * 2 - 1 }
}

Plan.Memo(&self, credit: bool): str {
    if self.urgent {
        return "Priority, \"first\""
    }
    return if credit { "Café" } else { "Cafe\u{301}" }
}

// Sample uses the generated JSON encoder and the normal CSV writer.
// A packed sample stores the compressed object in a strict alphabet.
SampleRow(w: mut Writer, a: &Arena, plan: &Plan, credit: bool, packed: bool): OutputError!void {
    entry := Details(reference: i64(plan.reference), memo: plan.Memo(credit), urgent: some(plan.urgent))
    var t := Text.New(a)
    var sink := t.Writer()
    try entry.FormatJson(mut sink)
    try sink.Flush()
    var metadata := t.Str()
    if packed {
        data := try compress.Zlib(a, metadata.AsBytes())
        b64 := try encoding.Base64Encode(a, data, encoding.Base64UrlRaw)
        metadata = try a.Fmt("z:{b64}", (b64))
    }
    values := [
        try a.Fmt("{n}", (n: plan.Sequence(credit))),
        try a.Fmt("AC{id:03}", (id: plan.Id(credit))),
        CurrencyName(plan.currency),
        try a.Fmt("{n}", (n: plan.Cents(credit))),
        metadata,
    ]
    try csv.WriteRecord(w, &values, &csv.DefaultOptions)
}

Sample(w: mut Writer, a: &Arena, count: int, packed: bool): OutputError!void {
    var scratch := try a.Sub()
    defer scratch.Free()
    try csv.WriteRecord(w, &Heading, &csv.DefaultOptions)
    for i in 0..count {
        plan := Demo(i)
        for side in [false, true] {
            try SampleRow(w, &scratch, &plan, side, packed)
            scratch.Reset()
        }
    }
}

// Stress deliberately spells an equivalent object in another order,
// writes CRLF and omits false flags. JSON escapes carry a decomposed
// acute accent on debit rows, and raw UTF-8 a composed one on credit rows.
StreamRow(w: mut Writer, plan: &Plan, credit: bool): WriteError!void {
    try Print(w, "{seq},AC{id:03},{name},{cents},", (
        seq: plan.Sequence(credit),
        id: plan.Id(credit),
        name: CurrencyName(plan.currency),
        cents: plan.Cents(credit),
    ))
    try w.Str("\"{\"\"memo\"\":\"\"")
    if plan.urgent {
        try w.Str("Priority, \\\"\"first\\\"\"")
    } else if credit {
        try w.Str("Café")
    } else {
        try w.Str("Cafe\\u0301")
    }
    try w.Str("\"\",\"\"reference\"\":")
    try Print(w, "{n}", (n: plan.reference))
    if plan.urgent {
        try w.Str(",\"\"urgent\"\":true")
    }
    try w.Str("}\"\r\n")
}

struct Stream {
    count: int
    next: int
    chunk: int
    buf: [512]u8
    pos: int
    end: int
}

Stream.New(count: int, chunk: int): Stream {
    return Stream(count: count, next: -1, chunk: chunk, buf: [0; 512], pos: 0, end: 0)
}

Stream.Refill(mut self): ReadError!void {
    var target := text.Capped.New(mut self.buf[..])
    var w := target.Writer()
    if self.next < 0 {
        csv.WriteRecord(mut w, &Heading, &csv.DefaultOptions) else {
            fail ReadError
        }
    } else {
        plan := Demo(self.next)
        for side in [false, true] {
            StreamRow(mut w, &plan, side) else {
                fail ReadError
            }
        }
    }
    if target.Dropped() != 0 {
        fail ReadError
    }
    self.next += 1
    self.pos = 0
    self.end = target.Bytes().Len()
}

ReadStream(s: mut Stream, io: Io, buf: mut []u8): ReadError!int {
    var size := buf.Len()
    if size > s.chunk {
        size = s.chunk
    }
    var at := 0
    for at < size {
        if s.pos == s.end {
            if s.next == s.count {
                break
            }
            try s.Refill()
        }
        var n := s.end - s.pos
        if n > size - at {
            n = size - at
        }
        (mut buf[at..at + n]).CopyFrom(s.buf[s.pos..s.pos + n])
        at += n
        s.pos += n
    }
    return at
}

const StreamPort = text.Source[Stream].New(ReadStream)

// The reader's inline buffer is empty so every Next refill observes
// exactly the requested chunk size unless the stream ends earlier.
Stress(io: Io, a: &Arena, count: int, chunk: int): InputError!Journal from a {
    var state := Stream.New(count, chunk)
    var scratch: [1]u8 = [0]
    port := StreamPort
    var reader := port.Reader(io, mut state, mut scratch[..0])
    return try Reconcile(a, mut reader)
}
