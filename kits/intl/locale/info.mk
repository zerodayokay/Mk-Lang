// Why: ECMA-402 Intl.Locale Info proposal (ES2025+) exposes weekInfo,
// textInfo, hourCycles, calendars, collations, numberingSystems, and timeZones
// directly from CLDR supplemental tables.
//
// What: WeekInfo, TextDirection, HourCycle, and Locale info query methods
// (WeekInfo, TextInfo, HourCycles, Calendars, Collations, NumberingSystems,
// TimeZones).
//
// How: maximizes the locale to obtain its effective script and region, then
// binary-searches LINF and NUMF tables in the zero-copy MKCLDR01 Provider.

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

RegionTimeZonesCsv(region: str): str {
    if region == "US" { return "America/Adak,America/Anchorage,America/Boise,America/Chicago,America/Denver,America/Detroit,America/Indiana/Indianapolis,America/Los_Angeles,America/New_York,America/Phoenix,Pacific/Honolulu" }
    if region == "CA" { return "America/Edmonton,America/Halifax,America/Regina,America/St_Johns,America/Toronto,America/Vancouver,America/Winnipeg" }
    if region == "GB" { return "Europe/London" }
    if region == "DE" { return "Europe/Berlin,Europe/Busingen" }
    if region == "FR" { return "Europe/Paris" }
    if region == "ES" { return "Africa/Ceuta,Atlantic/Canary,Europe/Madrid" }
    if region == "IT" { return "Europe/Rome" }
    if region == "NL" { return "Europe/Amsterdam" }
    if region == "BE" { return "Europe/Brussels" }
    if region == "CH" { return "Europe/Zurich" }
    if region == "AT" { return "Europe/Vienna" }
    if region == "SE" { return "Europe/Stockholm" }
    if region == "NO" { return "Europe/Oslo" }
    if region == "DK" { return "Europe/Copenhagen" }
    if region == "FI" { return "Europe/Helsinki" }
    if region == "PL" { return "Europe/Warsaw" }
    if region == "CZ" { return "Europe/Prague" }
    if region == "HU" { return "Europe/Budapest" }
    if region == "RO" { return "Europe/Bucharest" }
    if region == "GR" { return "Europe/Athens" }
    if region == "PT" { return "Atlantic/Azores,Atlantic/Madeira,Europe/Lisbon" }
    if region == "IE" { return "Europe/Dublin" }
    if region == "UA" { return "Europe/Kyiv" }
    if region == "TR" { return "Europe/Istanbul" }
    if region == "RU" { return "Asia/Irkutsk,Asia/Kamchatka,Asia/Krasnoyarsk,Asia/Magadan,Asia/Novosibirsk,Asia/Omsk,Asia/Vladivostok,Asia/Yakutsk,Asia/Yekaterinburg,Europe/Kaliningrad,Europe/Moscow,Europe/Samara" }
    if region == "JP" { return "Asia/Tokyo" }
    if region == "CN" { return "Asia/Shanghai,Asia/Urumqi" }
    if region == "TW" { return "Asia/Taipei" }
    if region == "HK" { return "Asia/Hong_Kong" }
    if region == "KR" { return "Asia/Seoul" }
    if region == "IN" { return "Asia/Kolkata" }
    if region == "SG" { return "Asia/Singapore" }
    if region == "MY" { return "Asia/Kuala_Lumpur,Asia/Kuching" }
    if region == "TH" { return "Asia/Bangkok" }
    if region == "VN" { return "Asia/Ho_Chi_Minh" }
    if region == "PH" { return "Asia/Manila" }
    if region == "ID" { return "Asia/Jakarta,Asia/Jayapura,Asia/Makassar,Asia/Pontianak" }
    if region == "AU" { return "Australia/Adelaide,Australia/Brisbane,Australia/Darwin,Australia/Hobart,Australia/Melbourne,Australia/Perth,Australia/Sydney" }
    if region == "NZ" { return "Pacific/Auckland,Pacific/Chatham" }
    if region == "BR" { return "America/Belem,America/Cuiaba,America/Fortaleza,America/Manaus,America/Noronha,America/Recife,America/Rio_Branco,America/Sao_Paulo" }
    if region == "MX" { return "America/Cancun,America/Chihuahua,America/Hermosillo,America/Mazatlan,America/Merida,America/Mexico_City,America/Monterrey,America/Tijuana" }
    if region == "AR" { return "America/Argentina/Buenos_Aires" }
    if region == "CL" { return "America/Punta_Arenas,America/Santiago,Pacific/Easter" }
    if region == "CO" { return "America/Bogota" }
    if region == "PE" { return "America/Lima" }
    if region == "IL" { return "Asia/Jerusalem" }
    if region == "SA" { return "Asia/Riyadh" }
    if region == "AE" { return "Asia/Dubai" }
    if region == "IR" { return "Asia/Tehran" }
    if region == "PK" { return "Asia/Karachi" }
    if region == "EG" { return "Africa/Cairo" }
    if region == "ZA" { return "Africa/Johannesburg" }
    if region == "NG" { return "Africa/Lagos" }
    if region == "KE" { return "Africa/Nairobi" }
    if region == "ET" { return "Africa/Addis_Ababa" }
    if region == "MA" { return "Africa/Casablanca" }
    return ""
}

/// Returns the sorted canonical IANA time zones associated with `self.region`
/// per ECMA-402 `Intl.Locale.prototype.getTimeZones()`, or `none` when `self`
/// has no region subtag.
export Locale.TimeZones(&self, a: &Arena): OutOfMemory!?[]str from a {
    if self.region.Len() == 0 {
        return none
    }
    csv := RegionTimeZonesCsv(self.region)
    var out := List[str].New(a)
    if csv.Len() > 0 {
        b := csv.AsBytes()
        var start := 0
        for i in 0..b.Len() + 1 {
            if i == b.Len() || b[i] == b',' {
                try out.Push(try a.Dup(csv[start..i]))
                start = i + 1
            }
        }
    }
    return some(out.Done()[..])
}

/// Returns true if `ns` is a valid numeric numbering system in `NUMS`.
export IsValidNumberingSystem(p: &blob.Provider, ns: str): bool {
    return p.KvLookup(p.nums, 0, ns.AsBytes()).IsSome()
}
