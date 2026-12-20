// Why: ECMA-402 Intl.DateTimeFormat formats instants, time zone names, and
// date-time ranges using resolved CLDR calendar patterns and TZif zones;
// keeping formatting separate from pattern resolution keeps each file small.
//
// What: TimeZoneNames formatting (all 6 ECMA-402 forms), instant decomposition,
// LDML pattern token interpreter, and DateTimeFormat's FormatEpochMs,
// FormatEpochMsToParts, FormatRange, and FormatRangeToParts methods.
//
// How: decomposes UTC epoch milliseconds through time.Zone.OffsetAtSec and
// calendar.FromEpochDays, reads CLDR 47 TZN and DATE interval records from
// Provider with parent fallback, and emits structured DateTimePart slices.

import blob
import calendar
import number

// =========================================================================
// TimeZoneNames Formatting (All 6 ECMA-402 Forms)
// =========================================================================

FormatOffsetName(
    a: &Arena,
    p: &blob.Provider,
    ns: str,
    off_sec: i32,
    long_fmt: bool,
): OutOfMemory!str from a {
    if off_sec == 0 && !long_fmt {
        return "GMT"
    }
    var t := Text.New(a)
    try t.Push("GMT")
    abs_s := if off_sec < 0 { -i64(off_sec) } else { i64(off_sec) }
    try t.Push(if off_sec < 0 { "-" } else { "+" })
    hh := abs_s / 3600
    mm := (abs_s % 3600) / 60
    if long_fmt {
        h_raw := try number.DecVal.FromI64(hh).RawDecimalStr(a, 2)
        m_raw := try number.DecVal.FromI64(mm).RawDecimalStr(a, 2)
        try t.Push(try number.TransliterateDigits(a, p, ns, h_raw))
        try t.Push(":")
        try t.Push(try number.TransliterateDigits(a, p, ns, m_raw))
    } else {
        h_raw := try number.DecVal.FromI64(hh).RawDecimalStr(a, 1)
        try t.Push(try number.TransliterateDigits(a, p, ns, h_raw))
        if mm != 0 {
            m_raw := try number.DecVal.FromI64(mm).RawDecimalStr(a, 2)
            try t.Push(":")
            try t.Push(try number.TransliterateDigits(a, p, ns, m_raw))
        }
    }
    return t.Done()
}

// Looks up localized metazone name from Provider.tzn:
// field_idx: 1=longStd, 2=longDst, 3=longGen, 4=shortStd, 5=shortDst, 6=shortGen.
LookupMetaZoneName(p: &blob.Provider, start_idx: int, tz_iana: str, field_idx: int): str from p {
    if p.tzn.Len() < 8 {
        return ""
    }
    z2m_off := blob.SubOff(p.tzn, 0)
    mz_sid := p.KvLookup(p.tzn, z2m_off, tz_iana.AsBytes()) else {
        // CLDR 47 indexes the metazone by the former spelling.
        if tz_iana != "Africa/Asmara" { return "" }
        p.KvLookup(p.tzn, z2m_off, "Africa/Asmera".AsBytes()) else return ""
    }
    mz_bytes := p.StrBytes(mz_sid)
    loc_base := blob.SubOff(p.tzn, 1)
    var cur := start_idx
    for cur >= 0 {
        roff := int(blob.U32(p.tzn, loc_base + cur * 4))
        if roff != 0 && loc_base >= 0 && roff <= p.tzn.Len() - loc_base - 36 {
            rec := loc_base + roff
            mz_cnt := int(blob.U32(p.tzn, rec + 28))
            mz_base := rec + 36
            if mz_cnt < 0 || mz_cnt > (p.tzn.Len() - mz_base) / 28 {
                cur = p.ParentOf(cur)
                continue
            }
            var lo := 0
            var hi := mz_cnt
            for lo < hi {
                mid := lo + (hi - lo) / 2
                eoff := mz_base + mid * 28
                ksid := blob.U32(p.tzn, eoff)
                c := blob.CompareBytes(p.StrBytes(ksid), mz_bytes)
                if c == 0 {
                    s := p.Str(blob.U32(p.tzn, eoff + field_idx * 4))
                    if s.Len() > 0 {
                        return s
                    }
                    break
                }
                if c < 0 {
                    lo = mid + 1
                } else {
                    hi = mid
                }
            }
        }
        cur = p.ParentOf(cur)
    }
    return ""
}

DateTimeFormat.FormatTimeZoneName(
    &self,
    a: &Arena,
    style: TimeZoneNameStyle,
    off_sec: i32,
    is_dst: bool,
): OutOfMemory!str from a {
    if style == TimeZoneNameStyle.ShortOffset {
        return try FormatOffsetName(a, self.prov, self.ns, off_sec, false)
    }
    if style == TimeZoneNameStyle.LongOffset {
        return try FormatOffsetName(a, self.prov, self.ns, off_sec, true)
    }
    if self.tz_canonical == "UTC" || self.tz_canonical == "Etc/UTC" {
        return match style {
            .Long { "Coordinated Universal Time" }
            .LongGeneric { "Coordinated Universal Time" }
            _ { "UTC" }
        }
    }
    fidx := match style {
        .Long { if is_dst { 2 } else { 1 } }
        .Short { if is_dst { 5 } else { 4 } }
        .LongGeneric { 3 }
        .ShortGeneric { 6 }
        _ { 4 }
    }
    name := LookupMetaZoneName(self.prov, self.locale_idx, self.tz_canonical, fidx)
    if name.Len() > 0 {
        return try a.Dup(name)
    }
    // Fallback for generic: try standard name.
    if style == TimeZoneNameStyle.LongGeneric {
        s := LookupMetaZoneName(self.prov, self.locale_idx, self.tz_canonical, 1)
        if s.Len() > 0 { return try a.Dup(s) }
    } else if style == TimeZoneNameStyle.ShortGeneric {
        s := LookupMetaZoneName(self.prov, self.locale_idx, self.tz_canonical, 4)
        if s.Len() > 0 { return try a.Dup(s) }
    }
    return try FormatOffsetName(
        a,
        self.prov,
        self.ns,
        off_sec,
        style == TimeZoneNameStyle.Long || style == TimeZoneNameStyle.LongGeneric,
    )
}

// =========================================================================
// Instant Decomposition & Pattern Interpreter
// =========================================================================

struct LocalInstant {
    cd: calendar.CalendarDate
    hour: u8
    minute: u8
    second: u8
    ms: u16
    off_sec: i32
    is_dst: bool
}

DateTimeFormat.DecomposeEpochMs(&self, epoch_ms: i64): LocalInstant {
    // Floor division for negative pre-1970 timestamps.
    var sec := epoch_ms / 1000
    var rem_ms := epoch_ms % 1000
    if rem_ms < 0 {
        rem_ms += 1000
        sec -= 1
    }
    off_sec := self.zone.OffsetAtSec(sec)
    // Detect DST by comparing current offset against 6-month-away standard offset.
    o_prev := self.zone.OffsetAtSec(sec - 15778800)
    o_next := self.zone.OffsetAtSec(sec + 15778800)
    min_off := if o_prev < o_next { o_prev } else { o_next }
    is_dst := off_sec > min_off

    local_sec := sec + i64(off_sec)
    var local_days := local_sec / 86400
    var tod := local_sec % 86400
    if tod < 0 {
        tod += 86400
        local_days -= 1
    }
    hh := Trunc[u8](tod / 3600)
    mm := Trunc[u8]((tod % 3600) / 60)
    ss := Trunc[u8](tod % 60)
    cd := calendar.FromEpochDays(self.cal, local_days)
    return LocalInstant(
        cd,
        hour: hh,
        minute: mm,
        second: ss,
        ms: Trunc[u16](rem_ms),
        off_sec,
        is_dst,
    )
}

FormatDigitsPadded(
    a: &Arena,
    p: &blob.Provider,
    ns: str,
    val: i64,
    width: int,
): OutOfMemory!str from a {
    // RawDecimalStr already omits the sign, including for the i64 minimum.
    raw := try number.DecVal.FromI64(val).RawDecimalStr(a, width)
    return try number.TransliterateDigits(a, p, ns, raw)
}

// An East Asian leap month repeats the preceding month number. Its
// ordinal and all later ordinals are one higher than the displayed
// number. Keep the localized leap marker inside the month part.
DateTimeFormat.MonthPart(
    &self,
    a: &Arena,
    rec: int,
    cd: &calendar.CalendarDate,
    count: int,
): OutOfMemory!str from a {
    lunar := self.cal == calendar.CalendarId.Chinese || self.cal == calendar.CalendarId.Dangi
    num := if lunar { i64(cd.cldr_month_idx) + 1 } else { i64(cd.month) }
    var value := ""
    if count <= 2 {
        value = try FormatDigitsPadded(a, self.prov, self.ns, num, count)
    } else {
        w := if count >= 5 { 2 } else if count == 4 { 0 } else { 1 }
        name := CalMonthName(self.prov, rec, cd.cldr_month_idx, w)
        value = if name.Len() > 0 { try a.Dup(name) } else { try FormatDigitsPadded(
            a,
            self.prov,
            self.ns,
            num,
            1,
        ) }
    }
    if lunar && cd.is_leap_month {
        // Data profiles store text overrides only where they differ.
        var pat := CalLookupAvail(self.prov, rec, "@leap".AsBytes()) else { "{0}bis" }
        if count >= 3 {
            key := if count >= 5 { "@leap-narrow" } else if count == 4 { "@leap-wide" } else { "@leap-abbreviated" }
            if text_pat := CalLookupAvail(self.prov, rec, key.AsBytes()) {
                pat = text_pat
            }
        }
        if sides := pat.SplitOnce("{0}") {
            var t := Text.New(a)
            try t.Push(sides.before)
            try t.Push(value)
            try t.Push(sides.after)
            return t.Done()
        }
    }
    return value
}

DateTimeFormat.FormatPatternTokens(
    &self,
    a: &Arena into a,
    pat: str,
    inst: LocalInstant,
    src: number.PartSource,
): OutOfMemory![]DateTimePart from a {
    rec := FindCalRecord(self.prov, self.locale_idx, self.cal.CldrKey())
    var out := List[DateTimePart].New(a)
    pb := pat.AsBytes()
    n := pb.Len()
    var i := 0
    for i < n {
        c := pb[i]
        // Single-quoted literal
        if c == b'\'' {
            var lit := Text.New(a)
            if i + 1 < n && pb[i + 1] == b'\'' {
                try lit.Push("'")
                i += 2
            } else {
                i += 1
                for i < n {
                    if pb[i] == b'\'' {
                        if i + 1 < n && pb[i + 1] == b'\'' {
                            try lit.Push("'")
                            i += 2
                            continue
                        }
                        i += 1
                        break
                    }
                    w := Utf8Step(pb, i)
                    try lit.Push(pat[i..i + w])
                    i += w
                }
            }
            if lit.Len() > 0 {
                try out.Push(DateTimePart(
                    kind: DateTimePartKind.Literal,
                    value: lit.Done(),
                    source: src,
                ))
            }
            continue
        }
        // Non-ASCII-letter -> literal run
        is_alpha := (c >= b'A' && c <= b'Z') || (c >= b'a' && c <= b'z')
        if !is_alpha {
            start := i
            i += 1
            for i < n {
                ch := pb[i]
                if ch == b'\'' || (ch >= b'A' && ch <= b'Z') || (ch >= b'a' && ch <= b'z') {
                    break
                }
                i += 1
            }
            try out.Push(DateTimePart(
                kind: DateTimePartKind.Literal,
                value: try a.Dup(pat[start..i]),
                source: src,
            ))
            continue
        }
        // Count consecutive identical pattern letters
        run_start := i
        for i < n && pb[i] == c {
            i += 1
        }
        cnt := i - run_start
        if c == b'G' {
            w := if cnt >= 5 { 2 } else if cnt == 4 { 0 } else { 1 }
            var en := CalEraName(self.prov, rec, inst.cd.era_idx, w)
            if en.Len() == 0 && self.cal == calendar.CalendarId.Japanese && inst.cd.era_idx >= 5 {
                // A minimal or older table has only the Gregorian names.
                greg := FindCalRecord(self.prov, self.locale_idx, "gregory")
                en = CalEraName(self.prov, greg, inst.cd.era_idx - 5, w)
            }
            val := if en.Len() > 0 { try a.Dup(en) } else { try a.Dup(inst.cd.era) }
            try out.Push(DateTimePart(kind: DateTimePartKind.Era, value: val, source: src))
        } else if c == b'y' || c == b'Y' || c == b'u' || c == b'r' || c == b'U' {
            // Era years are positive. ISO years and explicit extended
            // years keep their arithmetic sign, including in a range.
            year := if c == b'y' && inst.cd.era.Len() > 0 { inst.cd.era_year } else { inst.cd.year }
            digits := if cnt == 2 { year % 100 } else { year }
            width := if cnt >= 4 { 1 } else { cnt }
            var s := try FormatDigitsPadded(a, self.prov, self.ns, i64(digits), width)
            if year < 0 {
                var signed := Text.New(a)
                try signed.Push("-")
                try signed.Push(s)
                s = signed.Done()
            }
            pk := if c == b'r' { DateTimePartKind.RelatedYear } else { DateTimePartKind.Year }
            try out.Push(DateTimePart(kind: pk, value: s, source: src))
        } else if c == b'M' || c == b'L' {
            value := try self.MonthPart(a, rec, &inst.cd, cnt)
            try out.Push(DateTimePart(kind: DateTimePartKind.Month, value, source: src))
        } else if c == b'd' {
            s := try FormatDigitsPadded(
                a,
                self.prov,
                self.ns,
                i64(inst.cd.day),
                if cnt >= 2 { 2 } else { 1 },
            )
            try out.Push(DateTimePart(kind: DateTimePartKind.Day, value: s, source: src))
        } else if c == b'E' || c == b'c' || c == b'e' {
            w := if cnt >= 5 { 2 } else if cnt == 4 { 0 } else { 1 }
            wn := CalWeekday(self.prov, rec, inst.cd.day_of_week, w)
            try out.Push(DateTimePart(
                kind: DateTimePartKind.Weekday,
                value: try a.Dup(wn),
                source: src,
            ))
        } else if c == b'a' || c == b'b' || c == b'B' {
            w := if cnt >= 5 { 2 } else if cnt == 4 { 0 } else { 1 }
            dp := CalAmPm(self.prov, rec, inst.hour >= 12, w)
            try out.Push(DateTimePart(
                kind: DateTimePartKind.DayPeriod,
                value: try a.Dup(dp),
                source: src,
            ))
        } else if c == b'h' {
            var h12 := int(inst.hour) % 12
            if h12 == 0 { h12 = 12 }
            s := try FormatDigitsPadded(
                a,
                self.prov,
                self.ns,
                i64(h12),
                if cnt >= 2 { 2 } else { 1 },
            )
            try out.Push(DateTimePart(kind: DateTimePartKind.Hour, value: s, source: src))
        } else if c == b'K' {
            h11 := int(inst.hour) % 12
            s := try FormatDigitsPadded(
                a,
                self.prov,
                self.ns,
                i64(h11),
                if cnt >= 2 { 2 } else { 1 },
            )
            try out.Push(DateTimePart(kind: DateTimePartKind.Hour, value: s, source: src))
        } else if c == b'H' {
            s := try FormatDigitsPadded(
                a,
                self.prov,
                self.ns,
                i64(inst.hour),
                if cnt >= 2 { 2 } else { 1 },
            )
            try out.Push(DateTimePart(kind: DateTimePartKind.Hour, value: s, source: src))
        } else if c == b'k' {
            h24 := if inst.hour == 0 { 24 } else { int(inst.hour) }
            s := try FormatDigitsPadded(
                a,
                self.prov,
                self.ns,
                i64(h24),
                if cnt >= 2 { 2 } else { 1 },
            )
            try out.Push(DateTimePart(kind: DateTimePartKind.Hour, value: s, source: src))
        } else if c == b'm' {
            s := try FormatDigitsPadded(
                a,
                self.prov,
                self.ns,
                i64(inst.minute),
                if cnt >= 2 { 2 } else { 1 },
            )
            try out.Push(DateTimePart(kind: DateTimePartKind.Minute, value: s, source: src))
        } else if c == b's' {
            s := try FormatDigitsPadded(
                a,
                self.prov,
                self.ns,
                i64(inst.second),
                if cnt >= 2 { 2 } else { 1 },
            )
            try out.Push(DateTimePart(kind: DateTimePartKind.Second, value: s, source: src))
        } else if c == b'S' {
            fc := if cnt > 3 { 3 } else { cnt }
            scaled := if fc == 1 { int(inst.ms) / 100 } else if fc == 2 { int(inst.ms) / 10 } else { int(inst.ms) }
            s := try FormatDigitsPadded(a, self.prov, self.ns, i64(scaled), fc)
            try out.Push(DateTimePart(
                kind: DateTimePartKind.FractionalSecond,
                value: s,
                source: src,
            ))
        } else if c == b'z' || c == b'Z' || c == b'O' || c == b'v' || c == b'V' {
            tstyle := if c == b'O' {
                if cnt >= 4 { TimeZoneNameStyle.LongOffset } else { TimeZoneNameStyle.ShortOffset }
            } else if c == b'v' || c == b'V' {
                if cnt >= 4 { TimeZoneNameStyle.LongGeneric } else { TimeZoneNameStyle.ShortGeneric }
            } else if c == b'Z' {
                TimeZoneNameStyle.LongOffset
            } else {
                if cnt >= 4 { TimeZoneNameStyle.Long } else { TimeZoneNameStyle.Short }
            }
            tzs := try self.FormatTimeZoneName(a, tstyle, inst.off_sec, inst.is_dst)
            try out.Push(DateTimePart(kind: DateTimePartKind.TimeZoneName, value: tzs, source: src))
        }
    }
    return out.Done()[..]
}

JoinDtParts(a: &Arena, parts: []DateTimePart): OutOfMemory!str from a {
    var t := Text.New(a)
    for p in parts {
        try t.Push(p.value)
    }
    return t.Done()
}

/// Formats UTC milliseconds since Unix epoch into structured `DateTimePart` tokens.
export DateTimeFormat.FormatEpochMsToParts(
    &self,
    a: &Arena into a,
    epoch_ms: i64,
): OutOfMemory![]DateTimePart from a {
    inst := self.DecomposeEpochMs(epoch_ms)
    return try self.FormatPatternTokens(a, self.pattern, inst, number.PartSource.Shared)
}

/// Formats UTC milliseconds since Unix epoch into a localized date/time string.
export DateTimeFormat.FormatEpochMs(
    &self,
    a: &Arena into a,
    epoch_ms: i64,
): OutOfMemory!str from a {
    parts := try self.FormatEpochMsToParts(a, epoch_ms)
    return try JoinDtParts(a, parts)
}

/// ECMA-402 `Intl.DateTimeFormat.prototype.formatRangeToParts(startMs, endMs)`.
export DateTimeFormat.FormatRangeToParts(
    &self,
    a: &Arena into a,
    start_ms: i64,
    end_ms: i64,
): OutOfMemory![]DateTimePart from a {
    i1 := self.DecomposeEpochMs(start_ms)
    i2 := self.DecomposeEpochMs(end_ms)
    p1 := try self.FormatPatternTokens(a, self.pattern, i1, number.PartSource.StartRange)
    p2 := try self.FormatPatternTokens(a, self.pattern, i2, number.PartSource.EndRange)
    s1 := try JoinDtParts(a, p1)
    s2 := try JoinDtParts(a, p2)
    if s1 == s2 {
        var out := List[DateTimePart].New(a)
        for p in p1 {
            try out.Push(DateTimePart(
                kind: p.kind,
                value: p.value,
                source: number.PartSource.Shared,
            ))
        }
        return out.Done()[..]
    }
    // Check CLDR interval pattern if skeleton is known and greatest differing field matches.
    rec := FindCalRecord(self.prov, self.locale_idx, self.cal.CldrKey())
    if self.skeleton.Len() > 0 {
        diff := if i1.cd.year != i2.cd.year {
            "y"
        } else if i1.cd.month != i2.cd.month {
            "M"
        } else if i1.cd.day != i2.cd.day {
            "d"
        } else if (i1.hour < 12) != (i2.hour < 12) {
            "a"
        } else if i1.hour != i2.hour {
            "h"
        } else {
            "m"
        }
        var ik := Text.New(a)
        try ik.Push(self.skeleton)
        try ik.Push("|")
        try ik.Push(diff)
        var ipat_opt := CalLookupInterval(self.prov, rec, ik.Str().AsBytes())
        var expand_mmm := false
        if ipat_opt.IsNone() && self.skeleton == "yMMMMd" {
            ik.Clear()
            try ik.Push("yMMMd|")
            try ik.Push(diff)
            ipat_opt = CalLookupInterval(self.prov, rec, ik.Str().AsBytes())
            expand_mmm = true
        }
        if ipat_raw := ipat_opt {
            var ipat := try a.Dup(ipat_raw)
            if expand_mmm {
                var et := Text.New(a)
                eb := ipat.AsBytes()
                var ei := 0
                for ei < eb.Len() {
                    if ei + 2 < eb.Len() && eb[ei] == b'M' && eb[ei + 1] == b'M' && eb[ei + 2] == b'M' && (ei + 3 >= eb.Len() || eb[ei + 3] != b'M') {
                        try et.Push("MMMM")
                        ei += 3
                        continue
                    }
                    w := Utf8Step(eb, ei)
                    try et.Push(ipat[ei..ei + w])
                    ei += w
                }
                ipat = et.Done()
            }
            // Find split point in interval pattern where a field repeats.
            ib := ipat.AsBytes()
            var seen: [128]bool = [false; 128]
            var split_at := -1
            var k := 0
            var in_q := false
            for k < ib.Len() {
                ch := ib[k]
                if ch == b'\'' {
                    in_q = !in_q
                    k += 1
                    continue
                }
                if !in_q && ((ch >= b'A' && ch <= b'Z') || (ch >= b'a' && ch <= b'z')) {
                    if seen[int(ch)] {
                        split_at = k
                        break
                    }
                    seen[int(ch)] = true
                    for k < ib.Len() && ib[k] == ch {
                        k += 1
                    }
                    continue
                }
                k += 1
            }
            if split_at > 0 {
                // Separate trailing literal of first half as Shared separator.
                var sep_start := split_at
                for sep_start > 0 {
                    ch := ib[sep_start - 1]
                    if (ch >= b'A' && ch <= b'Z') || (ch >= b'a' && ch <= b'z') {
                        break
                    }
                    sep_start -= 1
                }
                fp1 := try self.FormatPatternTokens(
                    a,
                    ipat[0..sep_start],
                    i1,
                    number.PartSource.StartRange,
                )
                fp2 := try self.FormatPatternTokens(
                    a,
                    ipat[split_at..ib.Len()],
                    i2,
                    number.PartSource.EndRange,
                )
                var out := List[DateTimePart].New(a)
                for p in fp1 { try out.Push(p) }
                if sep_start < split_at {
                    try out.Push(DateTimePart(
                        kind: DateTimePartKind.Literal,
                        value: try a.Dup(ipat[sep_start..split_at]),
                        source: number.PartSource.Shared,
                    ))
                }
                for p in fp2 { try out.Push(p) }
                return out.Done()[..]
            }
        }
    }
    // Standard CLDR intervalFormatFallback ("{0} – {1}").
    fb := if rec >= 0 && rec + 168 <= self.prov.date_sec.Len() {
        s := self.prov.Str(blob.U32(self.prov.date_sec, rec + 164))
        if s.Len() > 0 { s } else { "{0} – {1}" }
    } else {
        "{0} – {1}"
    }
    var out := List[DateTimePart].New(a)
    fbb := fb.AsBytes()
    var i := 0
    for i < fbb.Len() {
        if i + 2 < fbb.Len() && fbb[i] == b'{' && fbb[i + 2] == b'}' {
            if fbb[i + 1] == b'0' {
                for p in p1 { try out.Push(p) }
                i += 3
                continue
            }
            if fbb[i + 1] == b'1' {
                for p in p2 { try out.Push(p) }
                i += 3
                continue
            }
        }
        ls := i
        for i < fbb.Len() {
            if i + 2 < fbb.Len() && fbb[i] == b'{' && (fbb[i + 1] == b'0' || fbb[i + 1] == b'1') && fbb[i + 2] == b'}' {
                break
            }
            i += 1
        }
        try out.Push(DateTimePart(
            kind: DateTimePartKind.Literal,
            value: try a.Dup(fb[ls..i]),
            source: number.PartSource.Shared,
        ))
    }
    return out.Done()[..]
}

/// ECMA-402 `Intl.DateTimeFormat.prototype.formatRange(startMs, endMs)`.
export DateTimeFormat.FormatRange(
    &self,
    a: &Arena into a,
    start_ms: i64,
    end_ms: i64,
): OutOfMemory!str from a {
    parts := try self.FormatRangeToParts(a, start_ms, end_ms)
    return try JoinDtParts(a, parts)
}
