// Why: one malformed reading must invalidate the batch even when it is
// followed by valid input or occurs in a field the importer ignores.
// What: the streaming decoder for one reading.
// How: keep key presence in a bitset, validate each scalar at its original
// offset and return a value with no references into the input text.

import std.json
import std.decimal
import std.math
import std.time

struct Reading {
    key: Key
    seq: u64
    day: i64
    value: f64
    scale: f32
    bias: i64
    active: bool
    samples: u64
}

FieldBit(key: str): u32 {
    match key {
        "id" { return 1 }
        "seq" { return 2 }
        "value" { return 4 }
        "day" { return 8 }
        "rate" { return 16 }
        "bias" { return 32 }
        "scale" { return 64 }
        "active" { return 128 }
        "samples" { return 256 }
        "name" { return 512 }
        "unit" { return 1024 }
        "retired" { return 2048 }
        "meta" { return 4096 }
        _ { return 0 }
    }
}

impl json.Decode for Reading {
    DecodeJson(a: &Arena, d: mut json.Decoder): json.Error!Reading from a {
        var o := try d.BeginObject(a)
        var r := Reading(active: true, scale: 1.0, samples: 1, ..zero)
        var seen: u32 = 0
        for key := try d.NextKey(a, mut o) {
            bit := FieldBit(key)
            if bit & seen != 0 {
                try d.Repeated(&o)
            }
            seen |= bit
            at := o.Key()
            match key {
                "id" {
                    text := try d.ReadStrBorrowed(a)
                    r.key.meter = Meter(text) else fail json.Mismatch(offset: at)
                    if r.key.meter.IsNil() { fail json.Mismatch(offset: at) }
                }
                "seq" { r.seq = try d.ReadU64() }
                "value" { r.value = try d.ReadF64() }
                "day" {
                    r.day = try d.ReadI64()
                    if r.day < time.MinCivilDay || r.day > time.MaxCivilDay {
                        fail json.Mismatch(offset: at)
                    }
                }
                "rate" {
                    raw := try d.ReadNumber()
                    r.key.rate = decimal.Parse(raw) else fail json.Mismatch(offset: at)
                    if r.key.rate.Coefficient() < 0 { fail json.Mismatch(offset: at) }
                }
                "bias" { r.bias = try d.ReadIntRange(-32768, 32767) }
                "samples" { r.samples = try d.ReadUintRange(65535) }
                "scale" { r.scale = try d.ReadF32() }
                "active" { r.active = try d.ReadBool() }
                "name" {
                    if !(try d.TryNull()) {
                        name := try d.ReadStr(a)
                        if name.Trim().Len() == 0 || name.Len() > 128 {
                            fail json.Mismatch(offset: at)
                        }
                    }
                }
                "unit" {
                    unit := try d.ReadStrBorrowed(a)
                    if unit != "Wh" && unit != "L" && unit != "count" {
                        fail json.Mismatch(offset: at)
                    }
                }
                "retired" { try d.ReadNull() }
                "meta" { try d.SkipValue(a) }
                _ { try d.SkipUnknown(a, mut o, key) }
            }
        }
        if o.Count() < 3 || seen & 7 != 7 || !math.IsFinite(r.value) || !math.IsFiniteF32(r.scale) {
            fail json.Mismatch(offset: o.Open())
        }
        return r
    }
}

Need(d: mut json.Decoder, kind: json.Kind): json.Error!void {
    if try d.Peek() != kind { fail d.Mismatched() }
}
