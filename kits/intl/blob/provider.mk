// Why: kits/intl reads CLDR 47 and UCA 16 tables directly from static
// read-only MKCLDR01 binary bytes without deserialization, unsafe, or startup
// heap allocation.
//
// What: Error, Provider (FromBytes, VersionHash, IsMinimal, U16, U32, I32,
// StrBytes, Str, KvLookup, ListContains, FindLocale, ParentOf, LocaleTag,
// LocaleRtl, LocaleCount, Section).
//
// How: validates the 32-byte MKCLDR01 header and sorted 12-byte section
// directory once in FromBytes, storing pre-sliced views for all 16 sections.

/// The binary CLDR+UCA data blob is malformed or has an unsupported version.
export error InvalidBlob

/// Zero-copy view over a validated MKCLDR01 binary CLDR+UCA data blob.
export plain view struct Provider {
    /// Raw blob bytes.
    export raw: []u8
    /// Pinned CLDR+UCA SHA-256 prefix hash.
    export version_hash: u64
    /// True when loaded from the compact BakedMinimal profile.
    export is_minimal: bool
    /// Deduplicated UTF-8 string pool (`STRP`).
    export strp: []u8
    /// Locale directory (`LOCS`).
    export locs: []u8
    /// Likely subtags (`LKSB`).
    export lksb: []u8
    /// Canonicalization aliases (`ALIA`).
    export alia: []u8
    /// Locale info supplemental tables (`LINF`).
    export linf: []u8
    /// Numbering systems (`NUMS`).
    export nums: []u8
    /// Compiled plural rules bytecode (`PLRL`).
    export plrl: []u8
    /// Per-locale NumberFormat data (`NUMF`).
    export numf: []u8
    /// Per-locale ListFormat patterns (`LIST`).
    export list_sec: []u8
    /// Per-locale RelativeTimeFormat patterns (`RELT`).
    export relt: []u8
    /// Per-locale Unit and DurationFormat patterns (`UNIT`).
    export unit_sec: []u8
    /// Per-locale DisplayNames tables (`DISP`).
    export disp: []u8
    /// Per-locale calendar and DateTimeFormat tables (`DATE`).
    export date_sec: []u8
    /// TimeZoneNames and MetaZone tables (`TZN `).
    export tzn: []u8
    /// UCA 16 DUCET collation and locale tailoring tables (`UCA `).
    export uca: []u8
    /// CJK and SE-Asian word segmenter dictionary (`SEGD`).
    export segd: []u8
}

/// Reads an unsigned 8-bit integer from `b[off]`, returning 0 if out of range.
export U8(b: []u8, off: int): u8 {
    if off < 0 || off >= b.Len() {
        return 0
    }
    return b[off]
}

/// Validates a counted fixed-stride table header `[count: u32][entries...]`
/// at `sec[off..]`, returning `count` when all `count * stride` bytes fit
/// within `sec`, or `0` if truncated or invalid.
export TableCount(sec: []u8, off: int, stride: int): int {
    if off < 0 || stride <= 0 || off + 4 > sec.Len() {
        return 0
    }
    cnt := int(U32(sec, off))
    if cnt <= 0 || cnt > (sec.Len() - (off + 4)) / stride {
        return 0
    }
    return cnt
}

/// Reads an unsigned 16-bit little-endian integer from `b[off..off+2]`.
export U16(b: []u8, off: int): u16 {
    if off < 0 || off + 2 > b.Len() {
        return 0
    }
    return u16(b[off]) | (u16(b[off + 1]) << 8)
}

/// Reads an unsigned 32-bit little-endian integer from `b[off..off+4]`.
export U32(b: []u8, off: int): u32 {
    if off < 0 || off + 4 > b.Len() {
        return 0
    }
    return u32(b[off]) | (u32(b[off + 1]) << 8) | (u32(b[off + 2]) << 16) | (u32(b[off + 3]) << 24)
}

/// Reads a signed 32-bit little-endian integer from `b[off..off+4]`.
export I32(b: []u8, off: int): i32 {
    return Trunc[i32](U32(b, off))
}

/// Reads an unsigned 64-bit little-endian integer from `b[off..off+8]`.
export U64(b: []u8, off: int): u64 {
    lo := u64(U32(b, off))
    hi := u64(U32(b, off + 4))
    return lo | (hi << 32)
}

// Tag4 encodes a 4-byte ASCII section tag as little-endian u32.
Tag4(a: u8, b: u8, c: u8, d: u8): u32 {
    return u32(a) | (u32(b) << 8) | (u32(c) << 16) | (u32(d) << 24)
}

/// Validates and wraps raw `MKCLDR01` binary bytes into a zero-copy `Provider`.
export Provider.FromBytes(data: []u8): InvalidBlob!Provider from data {
    n := data.Len()
    if n < 32 {
        fail InvalidBlob
    }
    if data[0] != b'M' || data[1] != b'K' || data[2] != b'C' || data[3] != b'L' ||
        data[4] != b'D' || data[5] != b'R' || data[6] != b'0' || data[7] != b'1' {
        fail InvalidBlob
    }
    ver := U32(data, 8)
    if ver != 1 {
        fail InvalidBlob
    }
    flags := U32(data, 12)
    scount := int(U32(data, 16))
    bsize := int(U32(data, 20))
    if bsize > n || scount <= 0 || 32 + scount * 12 > n {
        fail InvalidBlob
    }
    vhash := U64(data, 24)
    empty := data[0..0]
    var p := Provider(
        raw: data,
        version_hash: vhash,
        is_minimal: (flags & 2) != 0,
        strp: empty, locs: empty, lksb: empty, alia: empty,
        linf: empty, nums: empty, plrl: empty, numf: empty,
        list_sec: empty, relt: empty, unit_sec: empty, disp: empty,
        date_sec: empty, tzn: empty, uca: empty, segd: empty,
    )
    t_strp := Tag4(b'S', b'T', b'R', b'P')
    t_locs := Tag4(b'L', b'O', b'C', b'S')
    t_lksb := Tag4(b'L', b'K', b'S', b'B')
    t_alia := Tag4(b'A', b'L', b'I', b'A')
    t_linf := Tag4(b'L', b'I', b'N', b'F')
    t_nums := Tag4(b'N', b'U', b'M', b'S')
    t_plrl := Tag4(b'P', b'L', b'R', b'L')
    t_numf := Tag4(b'N', b'U', b'M', b'F')
    t_list := Tag4(b'L', b'I', b'S', b'T')
    t_relt := Tag4(b'R', b'E', b'L', b'T')
    t_unit := Tag4(b'U', b'N', b'I', b'T')
    t_disp := Tag4(b'D', b'I', b'S', b'P')
    t_date := Tag4(b'D', b'A', b'T', b'E')
    t_tzn := Tag4(b'T', b'Z', b'N', b' ')
    t_uca := Tag4(b'U', b'C', b'A', b' ')
    t_segd := Tag4(b'S', b'E', b'G', b'D')
    for i in 0..scount {
        eoff := 32 + i * 12
        tag := U32(data, eoff)
        soff := int(U32(data, eoff + 4))
        slen := int(U32(data, eoff + 8))
        if soff < 0 || slen < 0 || soff > n || slen > n - soff {
            fail InvalidBlob
        }
        sec := data[soff..soff + slen]
        if tag == t_strp {
            p.strp = sec
        } else if tag == t_locs {
            p.locs = sec
        } else if tag == t_lksb {
            p.lksb = sec
        } else if tag == t_alia {
            p.alia = sec
        } else if tag == t_linf {
            p.linf = sec
        } else if tag == t_nums {
            p.nums = sec
        } else if tag == t_plrl {
            p.plrl = sec
        } else if tag == t_numf {
            p.numf = sec
        } else if tag == t_list {
            p.list_sec = sec
        } else if tag == t_relt {
            p.relt = sec
        } else if tag == t_unit {
            p.unit_sec = sec
        } else if tag == t_disp {
            p.disp = sec
        } else if tag == t_date {
            p.date_sec = sec
        } else if tag == t_tzn {
            p.tzn = sec
        } else if tag == t_uca {
            p.uca = sec
        } else if tag == t_segd {
            p.segd = sec
        }
    }
    if p.strp.Len() < 2 || p.locs.Len() < 4 {
        fail InvalidBlob
    }
    loc_cnt := int(U32(p.locs, 0))
    if loc_cnt <= 0 || loc_cnt > (p.locs.Len() - 4) / 12 {
        fail InvalidBlob
    }
    return p
}

/// Returns the raw UTF-8 bytes of string ID `sid` in `STRP`.
export Provider.StrBytes(&self, sid: u32): []u8 from self {
    off := int(sid)
    if off < 0 || off + 2 > self.strp.Len() {
        return self.strp[0..0]
    }
    slen := int(U16(self.strp, off))
    if off + 2 + slen > self.strp.Len() {
        return self.strp[0..0]
    }
    return self.strp[off + 2..off + 2 + slen]
}

/// Returns the UTF-8 string for `sid` in `STRP` with zero allocation.
export Provider.Str(&self, sid: u32): str from self {
    if sid == 0 {
        return ""
    }
    bs := self.StrBytes(sid)
    return str.From(bs) else { "" }
}

/// Lexicographically compares two byte slices (-1, 0, or 1).
export CompareBytes(a: []u8, b: []u8): int {
    n := if a.Len() < b.Len() { a.Len() } else { b.Len() }
    for i in 0..n {
        if a[i] != b[i] {
            return if a[i] < b[i] { -1 } else { 1 }
        }
    }
    if a.Len() == b.Len() {
        return 0
    }
    return if a.Len() < b.Len() { -1 } else { 1 }
}

/// Binary-searches a sorted `[count: u32][key_sid: u32, val_sid: u32]*` table
/// at `sec[off..]` for exact UTF-8 key `key`, returning `some(val_sid)` or `none`.
export Provider.KvLookup(&self, sec: []u8, off: int, key: []u8): ?u32 {
    count := TableCount(sec, off, 8)
    if count == 0 {
        return none
    }
    base := off + 4
    var lo := 0
    var hi := count
    for lo < hi {
        mid := lo + (hi - lo) / 2
        ksid := U32(sec, base + mid * 8)
        c := CompareBytes(self.StrBytes(ksid), key)
        if c == 0 {
            return some(U32(sec, base + mid * 8 + 4))
        }
        if c < 0 {
            lo = mid + 1
        } else {
            hi = mid
        }
    }
    return none
}

/// Binary-searches a sorted `[count: u32][sid: u32]*` list at `sec[off..]`.
export Provider.ListContains(&self, sec: []u8, off: int, key: []u8): bool {
    count := TableCount(sec, off, 4)
    if count == 0 {
        return false
    }
    base := off + 4
    var lo := 0
    var hi := count
    for lo < hi {
        mid := lo + (hi - lo) / 2
        ksid := U32(sec, base + mid * 4)
        c := CompareBytes(self.StrBytes(ksid), key)
        if c == 0 {
            return true
        }
        if c < 0 {
            lo = mid + 1
        } else {
            hi = mid
        }
    }
    return false
}

/// Returns the number of locales stored in `LOCS`.
export Provider.LocaleCount(&self): int {
    return TableCount(self.locs, 0, 12)
}

/// Binary-searches `LOCS` for canonical tag `tag`, returning its locale index or -1.
export Provider.FindLocale(&self, tag: []u8): int {
    count := self.LocaleCount()
    if count == 0 {
        return -1
    }
    var lo := 0
    var hi := count
    for lo < hi {
        mid := lo + (hi - lo) / 2
        sid := U32(self.locs, 4 + mid * 12)
        c := CompareBytes(self.StrBytes(sid), tag)
        if c == 0 {
            return mid
        }
        if c < 0 {
            lo = mid + 1
        } else {
            hi = mid
        }
    }
    return -1
}

/// Returns the parent locale index of `idx`, or -1 for root (`"und"`).
export Provider.ParentOf(&self, idx: int): int {
    count := self.LocaleCount()
    if idx < 0 || idx >= count {
        return -1
    }
    return int(I32(self.locs, 4 + idx * 12 + 4))
}

/// Returns the canonical locale tag string of locale index `idx`.
export Provider.LocaleTag(&self, idx: int): str from self {
    count := self.LocaleCount()
    if idx < 0 || idx >= count {
        return "und"
    }
    return self.Str(U32(self.locs, 4 + idx * 12))
}

/// Reports whether locale index `idx` uses right-to-left character orientation.
export Provider.LocaleRtl(&self, idx: int): bool {
    count := self.LocaleCount()
    if idx < 0 || idx >= count {
        return false
    }
    return U8(self.locs, 4 + idx * 12 + 8) != 0
}

/// Returns the subtable byte offset stored at slot `slot` in a packed subtable header.
export SubOff(sec: []u8, slot: int): int {
    return int(U32(sec, slot * 4))
}
