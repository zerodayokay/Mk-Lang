// Why: comparing UUIDs as strings splits a single stream across case
// and hyphen variations. Numerically equal unit rates also belong together.
// What: the stream key and the canonical identifier command.
// How: parse the compact or grouped representation once. Equality and
// hashing use the same pair of fields.

import std.decimal
import std.uuid

struct Key {
    meter: uuid.Uuid
    rate: decimal.Decimal
}

impl Eq for Key {
    Eq(&self, other: &Key): bool {
        return self.meter.Eq(&other.meter) && self.rate.Eq(&other.rate)
    }
}

impl Hash for Key {
    Hash(&self, h: mut Hasher) {
        self.meter.Hash(h)
        self.rate.Hash(h)
    }
}

Meter(s: str): uuid.BadLength|uuid.BadSeparator|uuid.BadDigit!uuid.Uuid {
    if s.Len() == 32 { return try uuid.ParseCompact(s) }
    return try uuid.Parse(s)
}

Identify(sys: &System): Problem!void {
    args := sys.args
    if args.Len() != 3 && args.Len() != 4 { fail Invalid }
    var limit := uuid.TextLen
    if args.Len() == 4 {
        n := args[3].ParseInt() else fail Invalid
        if n < 0 || n > i64(uuid.TextLen) { fail Invalid }
        limit = Cast[int](n)
    }
    parsed := try Meter(args[2])
    stored := uuid.FromBytes(parsed.Bytes())
    var buf: [uuid.TextLen]u8 = [0; uuid.TextLen]
    rendered := try stored.WriteText(mut buf[..limit])
    again := try uuid.Parse(rendered)
    if !parsed.Eq(&again) { fail Inconsistent }
    var out := sys.Stdout()
    try {
        stored.Format(mut out)
        out.Flush()
        sys.Print(" nil {nil}\n", (nil: parsed.IsNil()))
    }
}
