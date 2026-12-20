// Why: repeated transmissions must never charge a meter twice.
// What: a report for strictly increasing sequences per meter and rate.
// How: the map retains just the last sequence per stream. A per-record
// arena is rewound after every reading. All charges use exact decimals.

import std.json
import std.decimal
import std.math

struct Report {
    records: int
    streams: int
    enabled: int
    units: u64
    charge: decimal.Decimal
    first: i64
    last: i64
}

Report.Add(mut self, r: &Reading): Problem!void {
    if self.records == 0 || r.day < self.first { self.first = r.day }
    if self.records == 0 || r.day > self.last { self.last = r.day }
    self.records += 1
    if !r.active { return }
    self.enabled += 1
    adjusted := r.value * f64(r.scale) + Cast[f64](r.bias)
    if !math.IsFinite(adjusted) { fail Invalid }
    per := math.CastSat[u32](adjusted)
    units := u64(per) * r.samples
    count := try decimal.New(Cast[i64](units), 0)
    amount := try r.key.rate.Mul(count)
    self.charge = try self.charge.Add(amount)
    self.units += units
}

Report.Show(&self, sys: &System): WriteError!void {
    try sys.Print(
        "records {records} streams {streams} active {enabled} days {first}..{last}\n",
        (
            records: self.records,
            streams: self.streams,
            enabled: self.enabled,
            first: self.first,
            last: self.last,
        ),
    )
    try sys.Print("units {units} charge {charge}\n", (units: self.units, charge: self.charge))
}

Batch(a: &Arena, heap: &Heap, text: str, strict: bool, limit: int): Problem!Report {
    var last := Map[Key, u64].New(a)
    var scratch := try Arena.New(heap)
    defer scratch.Free()
    options := json.DecodeOptions(
        max_depth: 16,
        max_keys: 32,
        reject_duplicate_keys: true,
        reject_unknown_keys: strict,
    )
    var d := json.Decoder.With(text, options)
    try Need(mut d, json.Kind.Array)
    var rows := try d.BeginArray()
    var report := Zero[Report]()
    for try d.NextElem(mut rows) {
        if rows.Count() > limit { fail json.Mismatch(offset: rows.Open()) }
        start := d.Offset()
        mark := scratch.Mark()
        try Need(mut d, json.Kind.Object)
        r := try Reading.DecodeJson(&scratch, mut d)
        var e := last.Entry(&r.key)
        if e.Found() {
            seq := e.Value().Must()
            if *seq >= r.seq { fail Sequence }
            *seq = r.seq
        } else {
            _ = try e.Insert(r.key, r.seq)
            report.streams += 1
        }
        try report.Add(&r)
        // Return retained capacity at regular batch boundaries.
        if report.records % 128 == 0 || d.Offset() - start > 16384 {
            scratch.Trim()
        } else {
            scratch.Rewind(mark)
        }
    }
    try d.End()
    if d.Offset() != text.Len() || rows.Count() != report.records { fail Inconsistent }
    return report
}
