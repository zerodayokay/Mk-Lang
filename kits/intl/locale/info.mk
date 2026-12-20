// Why: ECMA-402 Intl.Locale Info proposal (ES2025+) exposes weekInfo,
// textInfo, hourCycles, calendars, collations, numberingSystems, and timeZones
// using CLDR supplemental data and IANA territory assignments.
//
// What: WeekInfo, TextDirection, HourCycle, and Locale info query methods
// (WeekInfo, TextInfo, HourCycles, Calendars, Collations, NumberingSystems,
// TimeZones).
//
// How: maximizes the locale to obtain its effective script and region, then
// binary-searches LINF and NUMF tables in the zero-copy MKCLDR01 Provider.
// TimeZones uses only the explicit region and the generated zone.tab index.

import blob

/// Locale week layout per ECMA-402 `Intl.Locale.prototype.getWeekInfo()`.
/// Day numbers follow ISO 8601: 1 = Monday .. 7 = Sunday.
export struct WeekInfo {
    /// First day of the week (1 = Monday .. 7 = Sunday).
    export first_day: u8
    /// Minimum days in the first week of the year (1..7).
    export min_days: u8
    /// First weekend day (1..7).
    export weekend_start: u8
    /// Last weekend day (1..7).
    export weekend_end: u8
}

/// Character orientation for `Intl.Locale.prototype.getTextInfo()`.
export enum TextDirection {
    Ltr
    Rtl
}

/// Clock hour cycle for `Intl.Locale.prototype.getHourCycles()`.
export enum HourCycle {
    H11
    H12
    H23
    H24
}

/// Returns the canonical string for an `HourCycle`.
export HourCycle.Str(self): str {
    return match self {
        .H11 { "h11" }
        .H12 { "h12" }
        .H23 { "h23" }
        .H24 { "h24" }
    }
}

/// Parses `"h11"`, `"h12"`, `"h23"`, or `"h24"`.
export ParseHourCycle(s: str): ?HourCycle {
    if s == "h11" { return some(HourCycle.H11) }
    if s == "h12" { return some(HourCycle.H12) }
    if s == "h23" { return some(HourCycle.H23) }
    if s == "h24" { return some(HourCycle.H24) }
    return none
}

ParseFwDay(s: str): u8 {
    if s == "mon" { return 1 }
    if s == "tue" { return 2 }
    if s == "wed" { return 3 }
    if s == "thu" { return 4 }
    if s == "fri" { return 5 }
    if s == "sat" { return 6 }
    if s == "sun" { return 7 }
    return 0
}

LookupWeekEntry(p: &blob.Provider, region: []u8): ?WeekInfo {
    if p.linf.Len() < 28 {
        return none
    }
    off := blob.SubOff(p.linf, 0)
    count := blob.TableCount(p.linf, off, 8)
    if count == 0 {
        return none
    }
    base := off + 4
    var lo := 0
    var hi := count
    for lo < hi {
        mid := lo + (hi - lo) / 2
        eoff := base + mid * 8
        ksid := blob.U32(p.linf, eoff)
        c := blob.CompareBytes(p.StrBytes(ksid), region)
        if c == 0 {
            return some(WeekInfo(
                first_day: blob.U8(p.linf, eoff + 4),
                min_days: blob.U8(p.linf, eoff + 5),
                weekend_start: blob.U8(p.linf, eoff + 6),
                weekend_end: blob.U8(p.linf, eoff + 7),
            ))
        }
        if c < 0 {
            lo = mid + 1
        } else {
            hi = mid
        }
    }
    return none
}

/// Returns `WeekInfo` for `self` (respecting `-u-fw-` first-day override).
export Locale.WeekInfo(&self, a: &Arena, p: &blob.Provider): OutOfMemory!WeekInfo {
    maxed := try self.Maximize(a, p)
    var info := WeekInfo(first_day: 1, min_days: 1, weekend_start: 6, weekend_end: 7)
    if w := LookupWeekEntry(p, maxed.region.AsBytes()) {
        info = w
    } else if w := LookupWeekEntry(p, "001".AsBytes()) {
        info = w
    }
    if fw := self.FirstDayOfWeek() {
        d := ParseFwDay(fw)
        if d != 0 {
            info.first_day = d
        }
    }
    return info
}

/// Returns `TextDirection` (`Ltr` or `Rtl`) for `self`.
export Locale.TextInfo(&self, a: &Arena, p: &blob.Provider): OutOfMemory!TextDirection {
    maxed := try self.Maximize(a, p)
    if p.linf.Len() >= 28 {
        off_rtl := blob.SubOff(p.linf, 3)
        if p.ListContains(p.linf, off_rtl, maxed.script.AsBytes()) {
            return TextDirection.Rtl
        }
    }
    return TextDirection.Ltr
}

LookupTimeEntry(p: &blob.Provider, key: []u8): ?(pref: u8, mask: u8) {
    if p.linf.Len() < 28 {
        return none
    }
    off := blob.SubOff(p.linf, 1)
    count := blob.TableCount(p.linf, off, 8)
    if count == 0 {
        return none
    }
    base := off + 4
    var lo := 0
    var hi := count
    for lo < hi {
        mid := lo + (hi - lo) / 2
        eoff := base + mid * 8
        ksid := blob.U32(p.linf, eoff)
        c := blob.CompareBytes(p.StrBytes(ksid), key)
        if c == 0 {
            return some((pref: blob.U8(p.linf, eoff + 4), mask: blob.U8(p.linf, eoff + 5)))
        }
        if c < 0 {
            lo = mid + 1
        } else {
            hi = mid
        }
    }
    return none
}

CodeToHourCycle(code: u8): HourCycle {
    if code == 1 { return HourCycle.H12 }
    if code == 2 { return HourCycle.H11 }
    if code == 3 { return HourCycle.H24 }
    return HourCycle.H23
}

/// Returns the preferred hour cycle(s) for `self` (respecting `-u-hc-`).
export Locale.HourCycles(&self, a: &Arena, p: &blob.Provider): OutOfMemory![]HourCycle from a {
    if hcs := self.HourCycleStr() {
        if hc := ParseHourCycle(hcs) {
            out := try a.Slice[HourCycle](1)
            out[0] = hc
            return out[..]
        }
    }
    maxed := try self.Maximize(a, p)
    var lr := Text.New(a)
    try lr.Push(maxed.language)
    try lr.Push("-")
    try lr.Push(maxed.region)
    var found := LookupTimeEntry(p, lr.Str().AsBytes())
    if found.IsNone() {
        found = LookupTimeEntry(p, maxed.region.AsBytes())
    }
    if found.IsNone() {
        found = LookupTimeEntry(p, "001".AsBytes())
    }
    pref: u8 = if e := found { e.pref } else { 0 }
    mask: u8 = if e := found { e.mask } else { 1 }
    var count := 1
    for code in 0..4 {
        c := Trunc[u8](code)
        if c != pref && (mask & (1 << c)) != 0 {
            count += 1
        }
    }
    out := try a.Slice[HourCycle](count)
    out[0] = CodeToHourCycle(pref)
    var idx := 1
    for code in 0..4 {
        c := Trunc[u8](code)
        if c != pref && (mask & (1 << c)) != 0 {
            out[idx] = CodeToHourCycle(c)
            idx += 1
        }
    }
    return out[..]
}

/// Returns the preferred canonical calendar identifiers for `self` (respecting `-u-ca-`).
export Locale.Calendars(&self, a: &Arena, p: &blob.Provider): OutOfMemory![]str from a {
    var out := List[str].New(a)
    if ca := self.Calendar() {
        try out.Push(try a.Dup(ca))
        return out.Done()[..]
    }
    maxed := try self.Maximize(a, p)
    var csv := "gregory"
    if p.linf.Len() >= 28 {
        off_cal := blob.SubOff(p.linf, 2)
        if sid := p.KvLookup(p.linf, off_cal, maxed.region.AsBytes()) {
            csv = p.Str(sid)
        } else if sid := p.KvLookup(p.linf, off_cal, "001".AsBytes()) {
            csv = p.Str(sid)
        }
    }
    b := csv.AsBytes()
    var start := 0
    for i in 0..b.Len() + 1 {
        if i == b.Len() || b[i] == b',' {
            try out.Push(try a.Dup(csv[start..i]))
            start = i + 1
        }
    }
    return out.Done()[..]
}

/// Returns the preferred collation types for `self` (respecting `-u-co-`).
export Locale.Collations(&self, a: &Arena): OutOfMemory![]str from a {
    var out := List[str].New(a)
    if co := self.Collation() {
        try out.Push(try a.Dup(co))
        return out.Done()[..]
    }
    if self.language == "de" {
        try out.Push("phonebk")
        try out.Push("emoji")
        return out.Done()[..]
    }
    if self.language == "es" {
        try out.Push("trad")
        try out.Push("emoji")
        return out.Done()[..]
    }
    if self.language == "zh" {
        try out.Push("pinyin")
        try out.Push("stroke")
        return out.Done()[..]
    }
    try out.Push("emoji")
    return out.Done()[..]
}

/// Returns the preferred numbering systems for `self` (respecting `-u-nu-`).
export Locale.NumberingSystems(&self, a: &Arena, p: &blob.Provider): OutOfMemory![]str from a {
    var out := List[str].New(a)
    if nu := self.NumberingSystem() {
        try out.Push(try a.Dup(nu))
        return out.Done()[..]
    }
    loc_idx := try ResolveLocaleIndex(a, p, self)
    var cur := loc_idx
    if p.numf.Len() >= 8 {
        loc_off_base := blob.SubOff(p.numf, 1)
        for cur >= 0 {
            roff := int(blob.U32(p.numf, loc_off_base + cur * 4))
            if roff != 0 {
                ns_sid := blob.U32(p.numf, loc_off_base + roff)
                ns := p.Str(ns_sid)
                if ns.Len() > 0 {
                    try out.Push(try a.Dup(ns))
                    return out.Done()[..]
                }
            }
            cur = p.ParentOf(cur)
        }
    }
    try out.Push("latn")
    return out.Done()[..]
}

/// Returns sorted IANA zone names for the explicit region of this locale.
/// A missing region gives `none`. A region with no assigned zones gives
/// an empty slice. The read-only result uses static storage and the
/// lookup allocates nothing. The arena parameter is kept for compatibility.
export Locale.TimeZones(&self, a: &Arena): OutOfMemory!?[]str from a {
    if self.region.Len() == 0 {
        return none
    }
    names: []str = &TerritoryZones
    key := self.region.AsBytes()
    var lo := 0
    var hi := ZoneRegions.Len()
    for lo < hi {
        mid := lo + (hi - lo) / 2
        c := blob.CompareBytes(ZoneRegions[mid].AsBytes(), key)
        if c == 0 {
            start := int(ZoneOffsets[mid])
            end := int(ZoneOffsets[mid + 1])
            return some(names[start..end])
        }
        if c < 0 {
            lo = mid + 1
        } else {
            hi = mid
        }
    }
    return some(names[0..0])
}

/// Returns true if `ns` is a valid numeric numbering system in `NUMS`.
export IsValidNumberingSystem(p: &blob.Provider, ns: str): bool {
    return p.KvLookup(p.nums, 0, ns.AsBytes()).IsSome()
}
