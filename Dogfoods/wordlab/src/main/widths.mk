// Why: changing the low byte of a word is different from changing the
// entire word and truncating the result afterwards.
// What: one aligned memory operation per instruction.
// How: offsets are bytes, Copy and Fill counts are words. Parse checked
// the range before narrowing. All read-modify-write operations report
// the old word, including failed comparisons.

import std.atomic

struct Change {
    before: u64
    ok: bool
}

Seen(before: u64): Change {
    return Change(before, ok: true)
}

Read(data: &atomic.SharedBytes, bits: int, off: int): u64 {
    match bits {
        8 { return u64(data.Load8(off, atomic.Acquire)) }
        16 { return u64(data.Load16(off, atomic.Acquire)) }
        32 { return u64(data.Load32(off, atomic.Acquire)) }
        64 { return u64(data.Load64(off, atomic.Acquire)) }
        _ { Panic("wordlab width") }
    }
}

Apply(data: &atomic.SharedBytes, bits: int, off: int, step: Step): Change {
    match bits {
        8 { return Change8(data, off, step) }
        16 { return Change16(data, off, step) }
        32 { return Change32(data, off, step) }
        64 { return Change64(data, off, step) }
        _ { Panic("wordlab width") }
    }
}

Change8(data: &atomic.SharedBytes, off: int, step: Step): Change {
    v := Trunc[u8](step.arg)
    match step.op {
        Op.Set { data.Store8(off, v, atomic.Release) }
        Op.Fill { data.Fill8(0, v, Registers) }
        Op.Copy { data.Copy8(Cast[int](v) * 1, data, off, 1) }
        Op.Swap { return Seen(u64(data.Swap8(off, v))) }
        Op.Add { return Seen(u64(data.FetchAdd8(off, v))) }
        Op.Sub { return Seen(u64(data.FetchSub8(off, v))) }
        Op.And { return Seen(u64(data.FetchAnd8(off, v))) }
        Op.Or { return Seen(u64(data.FetchOr8(off, v))) }
        Op.Xor { return Seen(u64(data.FetchXor8(off, v))) }
        Op.Cas {
            (ok, value) := data.CompareExchange8(off, v, Trunc[u8](step.replacement))
            return Change(before: u64(value), ok)
        }
        Op.At {}
    }
    return Seen(0)
}

Change16(data: &atomic.SharedBytes, off: int, step: Step): Change {
    v := Trunc[u16](step.arg)
    match step.op {
        Op.Set { data.Store16(off, v, atomic.Release) }
        Op.Fill { data.Fill16(0, v, Registers) }
        Op.Copy { data.Copy16(Cast[int](v) * 2, data, off, 1) }
        Op.Swap { return Seen(u64(data.Swap16(off, v))) }
        Op.Add { return Seen(u64(data.FetchAdd16(off, v))) }
        Op.Sub { return Seen(u64(data.FetchSub16(off, v))) }
        Op.And { return Seen(u64(data.FetchAnd16(off, v))) }
        Op.Or { return Seen(u64(data.FetchOr16(off, v))) }
        Op.Xor { return Seen(u64(data.FetchXor16(off, v))) }
        Op.Cas {
            (ok, value) := data.CompareExchange16(off, v, Trunc[u16](step.replacement))
            return Change(before: u64(value), ok)
        }
        Op.At {}
    }
    return Seen(0)
}

Change32(data: &atomic.SharedBytes, off: int, step: Step): Change {
    v := Trunc[u32](step.arg)
    match step.op {
        Op.Set { data.Store32(off, v, atomic.Release) }
        Op.Fill { data.Fill32(0, v, Registers) }
        Op.Copy { data.Copy32(Cast[int](v) * 4, data, off, 1) }
        Op.Swap { return Seen(u64(data.Swap32(off, v))) }
        Op.Add { return Seen(u64(data.FetchAdd32(off, v))) }
        Op.Sub { return Seen(u64(data.FetchSub32(off, v))) }
        Op.And { return Seen(u64(data.FetchAnd32(off, v))) }
        Op.Or { return Seen(u64(data.FetchOr32(off, v))) }
        Op.Xor { return Seen(u64(data.FetchXor32(off, v))) }
        Op.Cas {
            (ok, value) := data.CompareExchange32(off, v, Trunc[u32](step.replacement))
            return Change(before: u64(value), ok)
        }
        Op.At {}
    }
    return Seen(0)
}

Change64(data: &atomic.SharedBytes, off: int, step: Step): Change {
    v := step.arg
    match step.op {
        Op.Set { data.Store64(off, v, atomic.Release) }
        Op.Fill { data.Fill64(0, v, Registers) }
        Op.Copy { data.Copy64(Cast[int](v) * 8, data, off, 1) }
        Op.Swap { return Seen(u64(data.Swap64(off, v))) }
        Op.Add { return Seen(u64(data.FetchAdd64(off, v))) }
        Op.Sub { return Seen(u64(data.FetchSub64(off, v))) }
        Op.And { return Seen(u64(data.FetchAnd64(off, v))) }
        Op.Or { return Seen(u64(data.FetchOr64(off, v))) }
        Op.Xor { return Seen(u64(data.FetchXor64(off, v))) }
        Op.Cas {
            (ok, value) := data.CompareExchange64(off, v, step.replacement)
            return Change(before: u64(value), ok)
        }
        Op.At {}
    }
    return Seen(0)
}
