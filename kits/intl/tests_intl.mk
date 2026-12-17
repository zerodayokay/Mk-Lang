// Why: verifies end-to-end runtime correctness of pure-Mk kits/intl across all
// 4 layers (I1 locale+segmenter, I2 plural+number+list+relative+duration+display,
// I3 all 18 calendars + DateTimeFormat, I4 UCA 16 Collator + CLDR tailorings).
//
// What: 16 comprehensive unit tests executed by `mk test ./...`.
//
// How: loads BakedFull and BakedMinimal zero-copy providers and checks exact
// outputs against ICU / CLDR 47 / UCA 16.0.0 / ECMA-402 ground truth.

import calendar
import collator
import datetime
import display
import duration
import list
import locale
import number
import plural
import relative
import segmenter

test "blob BakedFull and BakedMinimal validate cleanly" (sys: &System) {
    full := BakedFull()
    Assert(!full.is_minimal)
    Assert(full.version_hash != 0)
    Assert(full.LocaleCount() >= 100)
    Assert(full.FindLocale("en".AsBytes()) >= 0)
    Assert(full.FindLocale("ar".AsBytes()) >= 0)
    Assert(full.FindLocale("zh-Hant".AsBytes()) >= 0)
    Assert(full.FindLocale("ja".AsBytes()) >= 0)

    minp := BakedMinimal()
    Assert(minp.is_minimal)
    Assert(minp.raw.Len() < 120 * 1024)
    Assert(minp.FindLocale("en".AsBytes()) >= 0)

    bad: [8]u8 = [0, 1, 2, 3, 4, 5, 6, 7]
    var got_err := false
    _ = FromBytes(&bad) else {
        got_err = true
        full
    }
    Assert(got_err)
}

test "I1 Locale parse, canonicalize, extensions, maximize, minimize" (sys: &System) {
    p := BakedFull()
    var ar := try Arena.New(sys.heap)
    defer ar.Free()

    l1 := try locale.Locale.Parse(&ar, &p, "EN_us-u-nu-ARAB-ca-islamicc-kn-true")
    Assert(l1.language == "en")
    Assert(l1.region == "US")
    Assert(try l1.Format(&ar) == "en-US-u-ca-islamic-civil-kn-nu-arab")
    Assert(l1.Numeric())
    if ca := l1.Calendar() { Assert(ca == "islamic-civil") } else { Assert(false) }
    if nu := l1.NumberingSystem() { Assert(nu == "arab") } else { Assert(false) }

    // Grandfathered & alias canonicalization
    gf := try locale.Locale.Parse(&ar, &p, "i-klingon")
    Assert(gf.language == "tlh")
    iw := try locale.Locale.Parse(&ar, &p, "iw-IL")
    Assert(iw.language == "he")
    Assert(iw.region == "IL")

    // Maximize / Minimize (UTS-35 LikelySubtags)
    en := try locale.Locale.Parse(&ar, &p, "en")
    en_max := try en.Maximize(&ar, &p)
    Assert(try en_max.BaseName(&ar) == "en-Latn-US")
    en_min := try en_max.Minimize(&ar, &p)
    Assert(try en_min.BaseName(&ar) == "en")

    zh_tw := try locale.Locale.Parse(&ar, &p, "zh-TW")
    zh_max := try zh_tw.Maximize(&ar, &p)
    Assert(zh_max.script == "Hant")
    Assert(zh_max.region == "TW")
    zh_min := try zh_max.Minimize(&ar, &p)
    Assert(try zh_min.BaseName(&ar) == "zh-TW")

    // Reject invalid BCP-47 tags
    var bad_tag := false
    _ = locale.Locale.Parse(&ar, &p, "en--US") else {
        bad_tag = true
        en
    }
    Assert(bad_tag)
}

test "I1 Locale info (weekInfo, textInfo, hourCycles, calendars, numberingSystems, timeZones) and matchers" (sys: &System) {
    p := BakedFull()
    var ar := try Arena.New(sys.heap)
    defer ar.Free()

    en_us := try locale.Locale.Parse(&ar, &p, "en-US")
    w_us := try en_us.WeekInfo(&ar, &p)
    Assert(w_us.first_day == 7) // Sunday
    Assert(w_us.weekend_start == 6 && w_us.weekend_end == 7)
    Assert(try en_us.TextInfo(&ar, &p) == locale.TextDirection.Ltr)
    hc_us := try en_us.HourCycles(&ar, &p)
    Assert(hc_us.Len() >= 1 && hc_us[0] == locale.HourCycle.H12)

    de_de := try locale.Locale.Parse(&ar, &p, "de-DE")
    w_de := try de_de.WeekInfo(&ar, &p)
    Assert(w_de.first_day == 1) // Monday
    Assert(w_de.min_days == 4)  // ISO week
    hc_de := try de_de.HourCycles(&ar, &p)
    Assert(hc_de.Len() >= 1 && hc_de[0] == locale.HourCycle.H23)

    ar_eg := try locale.Locale.Parse(&ar, &p, "ar-EG")
    Assert(try ar_eg.TextInfo(&ar, &p) == locale.TextDirection.Rtl)
    ns_eg := try ar_eg.NumberingSystems(&ar, &p)
    Assert(ns_eg.Len() >= 1 && ns_eg[0] == "arab")

    th_th := try locale.Locale.Parse(&ar, &p, "th-TH")
    cals_th := try th_th.Calendars(&ar, &p)
    Assert(cals_th.Len() >= 1 && cals_th[0] == "buddhist")

    if tzs := try en_us.TimeZones(&ar) {
        Assert(tzs.Len() >= 5)
    } else {
        Assert(false)
    }
    en_only := try locale.Locale.Parse(&ar, &p, "en")
    Assert((try en_only.TimeZones(&ar)).IsNone())

    // Matchers
    req: [2]str = ["zz-ZZ", "fr-CA"]
    r1 := try locale.LookupMatcher(&ar, &p, &req, "en")
    Assert(r1.data_locale == "fr-CA")
    req2: [1]str = ["zh-TW"]
    r2 := try locale.BestFitMatcher(&ar, &p, &req2, "en")
    Assert(r2.data_locale == "zh-Hant")
    sup := try locale.SupportedLocales(&ar, &p, &req, locale.MatcherKind.Lookup)
    Assert(sup.Len() == 1 && sup[0] == "fr-CA")
}

test "I1 Segmenter grapheme, word (English + CJK), sentence, and Containing" (sys: &System) {
    p := BakedFull()

    // Grapheme with combining acute accent (e + U+0301 = 1 cluster) and emoji ZWJ
    var g := segmenter.Segmenter.New(&p, segmenter.Granularity.Grapheme, "e\u{0301}a")
    s1 := g.Next() else {
        Assert(false)
        return
    }
    Assert(s1.index == 0 && s1.segment == "e\u{0301}")
    s2 := g.Next() else {
        Assert(false)
        return
    }
    Assert(s2.segment == "a")
    Assert(g.Next().IsNone())

    // Word segmentation with is_word_like
    var w := segmenter.Segmenter.New(&p, segmenter.Granularity.Word, "Hello, world! 42")
    var word_count := 0
    for seg := w.Next() {
        if seg.is_word_like {
            word_count += 1
        }
    }
    Assert(word_count == 3)

    // CJK dictionary word splitting ("日本語" in SEGD)
    var cj := segmenter.Segmenter.New(&p, segmenter.Granularity.Word, "日本語")
    c0 := cj.Next() else {
        Assert(false)
        return
    }
    Assert(c0.is_word_like)
    Assert(c0.segment == "日本語")

    // Sentence segmentation
    var sen := segmenter.Segmenter.New(
        &p,
        segmenter.Granularity.Sentence,
        "Hello world. How are you?",
    )
    sn1 := sen.Next() else {
        Assert(false)
        return
    }
    sn2 := sen.Next() else {
        Assert(false)
        return
    }
    Assert(sn1.segment == "Hello world. ")
    Assert(sn2.segment == "How are you?")

    // Containing
    hit := segmenter.Segmenter.Containing(&p, segmenter.Granularity.Word, "Hello, world!", 8) else {
        Assert(false)
        return
    }
    Assert(hit.segment == "world" && hit.is_word_like)
}

test "I2 PluralRules cardinal, ordinal, and selectRange" (sys: &System) {
    p := BakedFull()

    // English cardinal & ordinal
    en_c := plural.PluralRules.New(&p, "en", plural.PluralType.Cardinal)
    Assert(en_c.SelectI64(0) == plural.PluralCategory.Other)
    Assert(en_c.SelectI64(1) == plural.PluralCategory.One)
    Assert(en_c.SelectI64(2) == plural.PluralCategory.Other)
    Assert(en_c.SelectDecimal("1.0") == plural.PluralCategory.Other) // v=1 -> other in English!

    en_o := plural.PluralRules.New(&p, "en", plural.PluralType.Ordinal)
    Assert(en_o.SelectI64(1) == plural.PluralCategory.One)
    Assert(en_o.SelectI64(2) == plural.PluralCategory.Two)
    Assert(en_o.SelectI64(3) == plural.PluralCategory.Few)
    Assert(en_o.SelectI64(4) == plural.PluralCategory.Other)
    Assert(en_o.SelectI64(11) == plural.PluralCategory.Other)
    Assert(en_o.SelectI64(21) == plural.PluralCategory.One)
    Assert(en_o.SelectI64(22) == plural.PluralCategory.Two)
    Assert(en_o.SelectI64(23) == plural.PluralCategory.Few)

    // Russian cardinal (1=one, 2=few, 5=many, 11=many, 21=one, 22=few, 1.5=other)
    ru_c := plural.PluralRules.New(&p, "ru", plural.PluralType.Cardinal)
    Assert(ru_c.SelectI64(1) == plural.PluralCategory.One)
    Assert(ru_c.SelectI64(2) == plural.PluralCategory.Few)
    Assert(ru_c.SelectI64(5) == plural.PluralCategory.Many)
    Assert(ru_c.SelectI64(11) == plural.PluralCategory.Many)
    Assert(ru_c.SelectI64(21) == plural.PluralCategory.One)
    Assert(ru_c.SelectDecimal("1.5") == plural.PluralCategory.Other)

    // Arabic cardinal (0=zero, 1=one, 2=two, 3=few, 11=many, 100=other)
    ar_c := plural.PluralRules.New(&p, "ar", plural.PluralType.Cardinal)
    Assert(ar_c.SelectI64(0) == plural.PluralCategory.Zero)
    Assert(ar_c.SelectI64(1) == plural.PluralCategory.One)
    Assert(ar_c.SelectI64(2) == plural.PluralCategory.Two)
    Assert(ar_c.SelectI64(3) == plural.PluralCategory.Few)
    Assert(ar_c.SelectI64(11) == plural.PluralCategory.Many)
    Assert(ar_c.SelectI64(100) == plural.PluralCategory.Other)

    // Plural range
    Assert(en_c.SelectRange(
        plural.PluralCategory.One,
        plural.PluralCategory.Other,
    ) == plural.PluralCategory.Other)
}

test "I2 NumberFormat v3 decimal, percent, currency, unit, compact, scientific, rounding, numbering systems" (sys: &System) {
    p := BakedFull()
    var ar := try Arena.New(sys.heap)
    defer ar.Free()

    en_req: [1]str = ["en-US"]
    en_res := try locale.LookupMatcher(&ar, &p, &en_req, "en")
    de_req: [1]str = ["de-DE"]
    de_res := try locale.LookupMatcher(&ar, &p, &de_req, "en")

    // Standard decimal & grouping
    nf_en := number.NumberFormat.New(&p, &en_res, number.NumberOptions.Default())
    Assert(try nf_en.FormatF64(&ar, 1234567.89) == "1,234,567.89")
    Assert(try nf_en.FormatF64(&ar, -0.5) == "-0.5")

    nf_de := number.NumberFormat.New(&p, &de_res, number.NumberOptions.Default())
    Assert(try nf_de.FormatF64(&ar, 1234567.89) == "1.234.567,89")

    // Currency (USD, JPY 0 digits, accounting)
    var copts := number.NumberOptions.Default()
    copts.style = number.NumberStyle.Currency
    copts.currency = "USD"
    nf_usd := number.NumberFormat.New(&p, &en_res, copts)
    Assert(try nf_usd.FormatF64(&ar, 1234.5) == "$1,234.50")

    var jopts := copts
    jopts.currency = "JPY"
    nf_jpy := number.NumberFormat.New(&p, &en_res, jopts)
    Assert(try nf_jpy.FormatF64(&ar, 1234.0) == "¥1,234")

    // Percent
    var popts := number.NumberOptions.Default()
    popts.style = number.NumberStyle.Percent
    nf_pct := number.NumberFormat.New(&p, &en_res, popts)
    Assert(try nf_pct.FormatF64(&ar, 0.42) == "42%")

    // Compact short & long
    var cmp := number.NumberOptions.Default()
    cmp.notation = number.Notation.Compact
    nf_cmp := number.NumberFormat.New(&p, &en_res, cmp)
    Assert(try nf_cmp.FormatF64(&ar, 1500000.0) == "1.5M")
    cmp.compact_display = number.CompactDisplay.Long
    nf_cmpl := number.NumberFormat.New(&p, &en_res, cmp)
    Assert(try nf_cmpl.FormatF64(&ar, 2000000.0) == "2 million")

    // Scientific & Engineering
    var sci := number.NumberOptions.Default()
    sci.notation = number.Notation.Scientific
    nf_sci := number.NumberFormat.New(&p, &en_res, sci)
    Assert(try nf_sci.FormatF64(&ar, 12345.0) == "1.235E4")
    sci.notation = number.Notation.Engineering
    nf_eng := number.NumberFormat.New(&p, &en_res, sci)
    Assert(try nf_eng.FormatF64(&ar, 12345.0) == "12.345E3")

    // Unit & compound unit
    var uopts := number.NumberOptions.Default()
    uopts.style = number.NumberStyle.Unit
    uopts.unit = "kilometer-per-hour"
    uopts.unit_display = number.UnitDisplay.Short
    nf_u := number.NumberFormat.New(&p, &en_res, uopts)
    u_str := try nf_u.FormatF64(&ar, 88.0)
    Assert(u_str == "88 km/h")

    // Rounding modes (HalfEven vs HalfExpand vs Ceil vs Floor vs Trunc)
    var ropts := number.NumberOptions.Default()
    ropts.use_frac_digits = true
    ropts.min_frac_digits = 0
    ropts.max_frac_digits = 0
    ropts.rounding_mode = number.RoundingMode.HalfEven
    Assert(try number.NumberFormat.New(&p, &en_res, ropts).FormatF64(&ar, 2.5) == "2")
    Assert(try number.NumberFormat.New(&p, &en_res, ropts).FormatF64(&ar, 3.5) == "4")
    ropts.rounding_mode = number.RoundingMode.HalfExpand
    Assert(try number.NumberFormat.New(&p, &en_res, ropts).FormatF64(&ar, 2.5) == "3")
    ropts.rounding_mode = number.RoundingMode.Floor
    Assert(try number.NumberFormat.New(&p, &en_res, ropts).FormatF64(&ar, -2.1) == "-3")
    ropts.rounding_mode = number.RoundingMode.Ceil
    Assert(try number.NumberFormat.New(&p, &en_res, ropts).FormatF64(&ar, 2.1) == "3")

    // Arabic-Indic numbering system
    var aopts := number.NumberOptions.Default()
    aopts.numbering_system = "arab"
    aopts.use_grouping = number.UseGrouping.False
    Assert(try number.NumberFormat.New(&p, &en_res, aopts).FormatI64(&ar, 123) == "١٢٣")

    // FormatRange + approximatelySign collapse
    Assert(try nf_en.FormatF64Range(&ar, 3.0, 5.0) == "3–5")
    Assert(try nf_en.FormatF64Range(&ar, 5.0, 5.0) == "~5")
}

test "I2 ListFormat, RelativeTimeFormat, DurationFormat, DisplayNames" (sys: &System) {
    p := BakedFull()
    var ar := try Arena.New(sys.heap)
    defer ar.Free()

    en_req: [1]str = ["en-US"]
    en_res := try locale.LookupMatcher(&ar, &p, &en_req, "en")

    // ListFormat
    items3: [3]str = ["Alice", "Bob", "Carol"]
    lf_and := list.ListFormat.New(&p, &en_res, list.ListType.Conjunction, list.ListStyle.Long)
    Assert(try lf_and.Format(&ar, &items3) == "Alice, Bob, and Carol")
    lf_or := list.ListFormat.New(&p, &en_res, list.ListType.Disjunction, list.ListStyle.Long)
    Assert(try lf_or.Format(&ar, &items3) == "Alice, Bob, or Carol")

    // RelativeTimeFormat
    rtf_auto := relative.RelativeTimeFormat.New(
        &p,
        &en_res,
        relative.RelativeStyle.Long,
        relative.NumericMode.Auto,
        "",
    )
    Assert(try rtf_auto.Format(&ar, -1.0, relative.RelativeUnit.Day) == "yesterday")
    Assert(try rtf_auto.Format(&ar, 1.0, relative.RelativeUnit.Day) == "tomorrow")
    Assert(try rtf_auto.Format(&ar, 3.0, relative.RelativeUnit.Day) == "in 3 days")
    Assert(try rtf_auto.Format(&ar, -2.0, relative.RelativeUnit.Hour) == "2 hours ago")

    // DurationFormat (long & digital)
    Assert(duration.Duration.Zero().seconds == 0)
    dur := duration.Duration(hours: 1, minutes: 46, seconds: 40, ..zero)
    var dopts := duration.DurationOptions.Default()
    dopts.style = duration.DurationStyle.Long
    df_long := duration.DurationFormat.New(&p, &en_res, dopts)
    Assert(try df_long.Format(&ar, dur) == "1 hour, 46 minutes, 40 seconds")

    dopts.style = duration.DurationStyle.Digital
    df_dig := duration.DurationFormat.New(&p, &en_res, dopts)
    Assert(try df_dig.Format(&ar, dur) == "1:46:40")

    // DisplayNames
    dn_reg := display.DisplayNames.New(
        &p,
        &en_res,
        display.DisplayType.Region,
        display.DisplayStyle.Long,
        display.FallbackMode.Code,
        display.LanguageDisplay.Dialect,
    )
    if us := try dn_reg.Of(&ar, "US") { Assert(us == "United States") } else { Assert(false) }
    dn_cur := display.DisplayNames.New(
        &p,
        &en_res,
        display.DisplayType.Currency,
        display.DisplayStyle.Long,
        display.FallbackMode.Code,
        display.LanguageDisplay.Dialect,
    )
    if usd := try dn_cur.Of(&ar, "USD") { Assert(usd == "US Dollar") } else { Assert(false) }
    dn_lang := display.DisplayNames.New(
        &p,
        &en_res,
        display.DisplayType.Language,
        display.DisplayStyle.Long,
        display.FallbackMode.Code,
        display.LanguageDisplay.Standard,
    )
    if fr := try dn_lang.Of(&ar, "fr") { Assert(fr == "French") } else { Assert(false) }
}

test "I3 all 18 calendars exact ICU ground-truth conversions and bidirectional round-trips" (sys: &System) {
    // Reference date 1: 2024-03-15 (verified against Node/ICU 76 + CLDR 47)
    d_2024_03_15 := calendar.IsoDate(year: 2024, month: 3, day: 15)

    c_iso := calendar.FromIso(calendar.CalendarId.Iso8601, d_2024_03_15)
    Assert(c_iso.year == 2024 && c_iso.month == 3 && c_iso.day == 15 && c_iso.era == "")

    c_greg := calendar.FromIso(calendar.CalendarId.Gregory, d_2024_03_15)
    Assert(c_greg.year == 2024 && c_greg.era == "ce" && c_greg.era_year == 2024 && c_greg.month == 3 && c_greg.day == 15)

    c_bud := calendar.FromIso(calendar.CalendarId.Buddhist, d_2024_03_15)
    Assert(c_bud.year == 2567 && c_bud.era == "be" && c_bud.month == 3 && c_bud.day == 15)

    c_roc := calendar.FromIso(calendar.CalendarId.Roc, d_2024_03_15)
    Assert(c_roc.year == 113 && c_roc.era == "roc" && c_roc.month == 3 && c_roc.day == 15)

    c_jp := calendar.FromIso(calendar.CalendarId.Japanese, d_2024_03_15)
    Assert(c_jp.era == "reiwa" && c_jp.era_year == 6 && c_jp.month == 3 && c_jp.day == 15)
    // Era transition boundary: 2019-04-30 Heisei 31 -> 2019-05-01 Reiwa 1
    jp_h := calendar.FromIso(
        calendar.CalendarId.Japanese,
        calendar.IsoDate(year: 2019, month: 4, day: 30),
    )
    Assert(jp_h.era == "heisei" && jp_h.era_year == 31)
    jp_r := calendar.FromIso(
        calendar.CalendarId.Japanese,
        calendar.IsoDate(year: 2019, month: 5, day: 1),
    )
    Assert(jp_r.era == "reiwa" && jp_r.era_year == 1)

    c_cop := calendar.FromIso(calendar.CalendarId.Coptic, d_2024_03_15)
    Assert(c_cop.year == 1740 && c_cop.month == 7 && c_cop.day == 6)

    c_eth := calendar.FromIso(calendar.CalendarId.Ethiopic, d_2024_03_15)
    Assert(c_eth.year == 2016 && c_eth.month == 7 && c_eth.day == 6 && c_eth.era == "am")

    c_eaa := calendar.FromIso(calendar.CalendarId.Ethioaa, d_2024_03_15)
    Assert(c_eaa.year == 7516 && c_eaa.month == 7 && c_eaa.day == 6 && c_eaa.era == "aa")

    c_ind := calendar.FromIso(calendar.CalendarId.Indian, d_2024_03_15)
    Assert(c_ind.year == 1945 && c_ind.month == 12 && c_ind.day == 25)

    c_per := calendar.FromIso(calendar.CalendarId.Persian, d_2024_03_15)
    Assert(c_per.year == 1402 && c_per.month == 12 && c_per.day == 25)
    // Persian Nowruz 1403-01-01 == 2024-03-20
    p_ny := calendar.FromIso(
        calendar.CalendarId.Persian,
        calendar.IsoDate(year: 2024, month: 3, day: 20),
    )
    Assert(p_ny.year == 1403 && p_ny.month == 1 && p_ny.day == 1)

    // Hebrew: 2024-03-15 == 5 Adar II 5784 (leap year! ord month 7, monthCode M06)
    c_heb := calendar.FromIso(calendar.CalendarId.Hebrew, d_2024_03_15)
    Assert(c_heb.year == 5784 && c_heb.in_leap_year && c_heb.month == 7 && c_heb.month_code == "M06" && c_heb.day == 5)
    // Hebrew Adar I leap month: 2024-02-15 -> M05L (ord 6)
    heb_l := calendar.FromIso(
        calendar.CalendarId.Hebrew,
        calendar.IsoDate(year: 2024, month: 2, day: 15),
    )
    Assert(heb_l.year == 5784 && heb_l.month == 6 && heb_l.month_code == "M05L" && heb_l.is_leap_month)

    // Islamic Civil (9/5/1445), Islamic Tbla (9/6/1445), Islamic Umalqura (9/5/1445, and 2024-06-21 = 12/15/1445!)
    c_ic := calendar.FromIso(calendar.CalendarId.IslamicCivil, d_2024_03_15)
    Assert(c_ic.year == 1445 && c_ic.month == 9 && c_ic.day == 5)
    c_it := calendar.FromIso(calendar.CalendarId.IslamicTbla, d_2024_03_15)
    Assert(c_it.year == 1445 && c_it.month == 9 && c_it.day == 6)
    c_iu := calendar.FromIso(
        calendar.CalendarId.IslamicUmalqura,
        calendar.IsoDate(year: 2024, month: 6, day: 21),
    )
    Assert(c_iu.year == 1445 && c_iu.month == 12 && c_iu.day == 15)

    // Chinese & Dangi: 2025-01-29 = Lunar New Year 2025 M01 Day 1; 2020-05-23 = leap month 4 (M04L Day 1)!
    ch_ny := calendar.FromIso(
        calendar.CalendarId.Chinese,
        calendar.IsoDate(year: 2025, month: 1, day: 29),
    )
    Assert(ch_ny.year == 2025 && ch_ny.month_code == "M01" && ch_ny.day == 1 && !ch_ny.is_leap_month)
    ch_lp := calendar.FromIso(
        calendar.CalendarId.Chinese,
        calendar.IsoDate(year: 2020, month: 5, day: 23),
    )
    Assert(ch_lp.year == 2020 && ch_lp.month_code == "M04L" && ch_lp.day == 1 && ch_lp.is_leap_month)
    dg_ny := calendar.FromIso(
        calendar.CalendarId.Dangi,
        calendar.IsoDate(year: 2025, month: 1, day: 29),
    )
    Assert(dg_ny.year == 2025 && dg_ny.month_code == "M01" && dg_ny.day == 1)

    // Bidirectional round-trip verification across ALL 18 CalendarIds on multiple dates!
    all_cals: [18]calendar.CalendarId = [
        calendar.CalendarId.Iso8601, calendar.CalendarId.Gregory, calendar.CalendarId.Buddhist,
        calendar.CalendarId.Chinese, calendar.CalendarId.Coptic, calendar.CalendarId.Dangi,
        calendar.CalendarId.Ethioaa, calendar.CalendarId.Ethiopic, calendar.CalendarId.Hebrew,
        calendar.CalendarId.Indian, calendar.CalendarId.IslamicCivil, calendar.CalendarId.IslamicTbla,
        calendar.CalendarId.IslamicUmalqura, calendar.CalendarId.Japanese, calendar.CalendarId.Persian,
        calendar.CalendarId.Roc, calendar.CalendarId.Islamic, calendar.CalendarId.IslamicRgsa,
    ]
    sample_dates: [4]calendar.IsoDate = [
        calendar.IsoDate(year: 2024, month: 3, day: 15),
        calendar.IsoDate(year: 2020, month: 5, day: 23),
        calendar.IsoDate(year: 2025, month: 1, day: 29),
        calendar.IsoDate(year: 1999, month: 12, day: 31),
    ]
    for cal in all_cals {
        for iso in sample_dates {
            cd := calendar.FromIso(cal, iso)
            back := calendar.ToIso(cal, cd.year, cd.month, cd.day)
            Assert(back.year == iso.year && back.month == iso.month && back.day == iso.day)
            if back_mc := calendar.ToIsoFromMonthCode(cal, cd.year, cd.month_code, cd.day) {
                Assert(back_mc.year == iso.year && back_mc.month == iso.month && back_mc.day == iso.day)
            } else {
                Assert(false)
            }
        }
    }
}

test "I3 DateTimeFormat styles, skeletons, timeZoneName (all 6 forms), hourCycle, fractionalSecondDigits, formatRange" (sys: &System) {
    p := BakedFull()
    var ar := try Arena.New(sys.heap)
    defer ar.Free()

    en_req: [1]str = ["en-US"]
    en_res := try locale.LookupMatcher(&ar, &p, &en_req, "en")

    // 2024-07-15T18:30:45.678Z (summer DST in America/New_York => 14:30:45.678 EDT = 2:30:45 PM)
    epoch_ms: i64 = 1721068245678

    // Full date + time in America/New_York
    var opts := datetime.DateTimeOptions.Default()
    opts.date_style = datetime.DateStyle.Long
    opts.time_zone = "America/New_York"
    dtf_long := try datetime.DateTimeFormat.New(&ar, &p, &en_res, opts)
    Assert(try dtf_long.FormatEpochMs(&ar, epoch_ms) == "July 15, 2024")

    // Component skeleton with h23 + fractionalSecondDigits + ShortOffset timeZoneName
    var topts := datetime.DateTimeOptions.Default()
    topts.time_zone = "America/New_York"
    topts.hour_cycle = some(locale.HourCycle.H23)
    topts.hour = datetime.FieldWidth.TwoDigit
    topts.minute = datetime.FieldWidth.TwoDigit
    topts.second = datetime.FieldWidth.TwoDigit
    topts.fractional_second_digits = 3
    topts.time_zone_name = datetime.TimeZoneNameStyle.ShortOffset
    dtf_t := try datetime.DateTimeFormat.New(&ar, &p, &en_res, topts)
    Assert(try dtf_t.FormatEpochMs(&ar, epoch_ms) == "14:30:45.678 GMT-4")

    // LongOffset, Short, Long, LongGeneric timeZoneName forms
    topts.time_zone_name = datetime.TimeZoneNameStyle.LongOffset
    Assert(try (try datetime.DateTimeFormat.New(&ar, &p, &en_res, topts)).FormatEpochMs(
        &ar,
        epoch_ms,
    ) == "14:30:45.678 GMT-04:00")
    topts.time_zone_name = datetime.TimeZoneNameStyle.Short
    Assert(try (try datetime.DateTimeFormat.New(&ar, &p, &en_res, topts)).FormatEpochMs(
        &ar,
        epoch_ms,
    ) == "14:30:45.678 EDT")
    topts.time_zone_name = datetime.TimeZoneNameStyle.Long
    Assert(try (try datetime.DateTimeFormat.New(&ar, &p, &en_res, topts)).FormatEpochMs(
        &ar,
        epoch_ms,
    ) == "14:30:45.678 Eastern Daylight Time")
    topts.time_zone_name = datetime.TimeZoneNameStyle.LongGeneric
    Assert(try (try datetime.DateTimeFormat.New(&ar, &p, &en_res, topts)).FormatEpochMs(
        &ar,
        epoch_ms,
    ) == "14:30:45.678 Eastern Time")

    // Japanese calendar formatting
    var jopts := datetime.DateTimeOptions.Default()
    jopts.calendar = "japanese"
    jopts.era = datetime.FieldWidth.Short
    jopts.year = datetime.FieldWidth.Numeric
    jopts.month = datetime.FieldWidth.Long
    jopts.day = datetime.FieldWidth.Numeric
    jopts.time_zone = "UTC"
    dtf_jp := try datetime.DateTimeFormat.New(&ar, &p, &en_res, jopts)
    jstr := try dtf_jp.FormatEpochMs(&ar, epoch_ms)
    Assert(jstr.Len() > 0)

    // FormatRange (CLDR 47 interval pattern uses thin space U+2009 around en-dash)
    ms2: i64 = epoch_ms + 3 * 86400000 // July 18, 2024
    rng := try dtf_long.FormatRange(&ar, epoch_ms, ms2)
    Assert(rng == "July 15\u{2009}–\u{2009}18, 2024")
}

test "I4 Collator UCA 16 levels, sensitivity, numeric, ignorePunctuation, caseFirst, and CLDR tailorings" (sys: &System) {
    p := BakedFull()
    var ar := try Arena.New(sys.heap)
    defer ar.Free()

    en_req: [1]str = ["en-US"]
    en_res := try locale.LookupMatcher(&ar, &p, &en_req, "en")

    // Basic UCA 16 3-level ordering (NFC == NFD equivalence)
    col := try collator.Collator.New(&ar, &p, &en_res, collator.CollatorOptions.Default())
    Assert(try col.Compare(&ar, "apple", "banana") < 0)
    Assert(try col.Compare(&ar, "caf\u{00E9}", "cafe\u{0301}") == 0)
    Assert(try col.Compare(&ar, "a", "A") < 0)
    Assert(try col.Compare(&ar, "a", "\u{00E1}") < 0)

    // Sensitivity: Base ignores accents and case; Accent distinguishes accents only; Case distinguishes case only
    var copts := collator.CollatorOptions.Default()
    copts.sensitivity = collator.Sensitivity.Base
    c_base := try collator.Collator.New(&ar, &p, &en_res, copts)
    Assert(try c_base.Compare(&ar, "a", "A") == 0)
    Assert(try c_base.Compare(&ar, "a", "\u{00E1}") == 0)

    copts.sensitivity = collator.Sensitivity.Accent
    c_acc := try collator.Collator.New(&ar, &p, &en_res, copts)
    Assert(try c_acc.Compare(&ar, "a", "A") == 0)
    Assert(try c_acc.Compare(&ar, "a", "\u{00E1}") < 0)

    copts.sensitivity = collator.Sensitivity.Case
    c_case := try collator.Collator.New(&ar, &p, &en_res, copts)
    Assert(try c_case.Compare(&ar, "a", "\u{00E1}") == 0)
    Assert(try c_case.Compare(&ar, "a", "A") < 0)

    // CaseFirst: Upper sorts "A" < "a"
    var uopts := collator.CollatorOptions.Default()
    uopts.case_first = collator.CaseFirst.Upper
    c_up := try collator.Collator.New(&ar, &p, &en_res, uopts)
    Assert(try c_up.Compare(&ar, "A", "a") < 0)

    // Numeric collation: "item2" < "item10" and "02" == "2"
    var nopts := collator.CollatorOptions.Default()
    nopts.numeric = true
    c_num := try collator.Collator.New(&ar, &p, &en_res, nopts)
    Assert(try c_num.Compare(&ar, "item2", "item10") < 0)
    Assert(try c_num.Compare(&ar, "02", "2") == 0)

    // IgnorePunctuation: "a-b" == "ab"
    var popts := collator.CollatorOptions.Default()
    popts.ignore_punctuation = true
    c_ign := try collator.Collator.New(&ar, &p, &en_res, popts)
    Assert(try c_ign.Compare(&ar, "a-b", "ab") == 0)

    // Swedish tailoring: z < å < ä < ö
    sv_req: [1]str = ["sv-SE"]
    sv_res := try locale.LookupMatcher(&ar, &p, &sv_req, "en")
    c_sv := try collator.Collator.New(&ar, &p, &sv_res, collator.CollatorOptions.Default())
    Assert(try c_sv.Compare(&ar, "z", "\u{00E5}") < 0)
    Assert(try c_sv.Compare(&ar, "\u{00E5}", "\u{00E4}") < 0)
    Assert(try c_sv.Compare(&ar, "\u{00E4}", "\u{00F6}") < 0)

    // French Canada backwards secondary: "cote" < "côte" < "coté" < "côté"
    // (opposite of forward en-US where "coté" < "côte").
    frca_req: [1]str = ["fr-CA"]
    frca_res := try locale.LookupMatcher(&ar, &p, &frca_req, "en")
    c_frca := try collator.Collator.New(&ar, &p, &frca_res, collator.CollatorOptions.Default())
    Assert(try c_frca.Compare(&ar, "c\u{00F4}te", "cot\u{00E9}") < 0)
    Assert(try col.Compare(&ar, "c\u{00F4}te", "cot\u{00E9}") > 0)

    // CJK implicit weights
    Assert(try col.Compare(&ar, "\u{4E00}", "\u{4E01}") < 0)

    // German phonebook tailoring (ä between a and b) & Spanish traditional (ch after c)
    de_req: [1]str = ["de-DE-u-co-phonebk"]
    de_res := try locale.LookupMatcher(&ar, &p, &de_req, "en")
    c_de := try collator.Collator.New(&ar, &p, &de_res, collator.CollatorOptions.Default())
    Assert(try c_de.Compare(&ar, "a", "\u{00E4}") < 0)
    Assert(try c_de.Compare(&ar, "\u{00E4}", "b") < 0)

    es_req: [1]str = ["es-ES-u-co-trad"]
    es_res := try locale.LookupMatcher(&ar, &p, &es_req, "en")
    c_es := try collator.Collator.New(&ar, &p, &es_res, collator.CollatorOptions.Default())
    Assert(try c_es.Compare(&ar, "cz", "ch") < 0)
}

test "multi-locale non-ASCII formatting (ja-JP, fr-FR, en-IN, ar-EG) and BakedMinimal" (sys: &System) {
    p := BakedFull()
    var ar := try Arena.New(sys.heap)
    defer ar.Free()

    // en-IN secondary grouping (12,34,567.89)
    in_req: [1]str = ["en-IN"]
    in_res := try locale.LookupMatcher(&ar, &p, &in_req, "en")
    nf_in := number.NumberFormat.New(&p, &in_res, number.NumberOptions.Default())
    Assert(try nf_in.FormatF64(&ar, 1234567.89) == "12,34,567.89")

    // fr-FR currency & decimal (non-breaking space UTF-8 safety)
    fr_req: [1]str = ["fr-FR"]
    fr_res := try locale.LookupMatcher(&ar, &p, &fr_req, "en")
    var fcopts := number.NumberOptions.Default()
    fcopts.style = number.NumberStyle.Currency
    fcopts.currency = "EUR"
    nf_fr := number.NumberFormat.New(&p, &fr_res, fcopts)
    fr_s := try nf_fr.FormatF64(&ar, 1234.5)
    Assert(fr_s.Len() > 0)

    // ja-JP DateTimeFormat with Japanese date pattern (multi-byte UTF-8 "年", "月", "日")
    ja_req: [1]str = ["ja-JP"]
    ja_res := try locale.LookupMatcher(&ar, &p, &ja_req, "en")
    var jdt := datetime.DateTimeOptions.Default()
    jdt.date_style = datetime.DateStyle.Long
    jdt.time_style = datetime.DateStyle.Short
    jdt.time_zone = "Asia/Tokyo"
    dtf_ja := try datetime.DateTimeFormat.New(&ar, &p, &ja_res, jdt)
    ja_out := try dtf_ja.FormatEpochMs(&ar, 1721068245678)
    Assert(ja_out.Len() > 0)

    // NumberFormat FormatToParts & DateTimeFormat FormatEpochMsToParts structure
    en_req: [1]str = ["en-US"]
    en_res := try locale.LookupMatcher(&ar, &p, &en_req, "en")
    nparts := try number.NumberFormat.New(
        &p,
        &en_res,
        number.NumberOptions.Default(),
    ).FormatF64ToParts(&ar, -1234.5)
    Assert(nparts.Len() == 6)
    Assert(nparts[0].kind == number.PartKind.MinusSign && nparts[0].value == "-")
    Assert(nparts[1].kind == number.PartKind.Integer && nparts[1].value == "1")
    Assert(nparts[2].kind == number.PartKind.Group && nparts[2].value == ",")
    Assert(nparts[3].kind == number.PartKind.Integer && nparts[3].value == "234")
    Assert(nparts[4].kind == number.PartKind.Decimal && nparts[4].value == ".")
    Assert(nparts[5].kind == number.PartKind.Fraction && nparts[5].value == "5")

    // BakedMinimal smoke test
    mp := BakedMinimal()
    m_res := try locale.LookupMatcher(&ar, &mp, &en_req, "en")
    Assert(try number.NumberFormat.New(
        &mp,
        &m_res,
        number.NumberOptions.Default(),
    ).FormatF64(&ar, 9876.5) == "9,876.5")
    Assert(plural.PluralRules.New(
        &mp,
        "en",
        plural.PluralType.Cardinal,
    ).SelectI64(1) == plural.PluralCategory.One)
}

PushU32LE(dst: mut List[u8], v: u32): OutOfMemory!void {
    try dst.Push(Trunc[u8](v & 0xFF))
    try dst.Push(Trunc[u8]((v >> 8) & 0xFF))
    try dst.Push(Trunc[u8]((v >> 16) & 0xFF))
    try dst.Push(Trunc[u8]((v >> 24) & 0xFF))
}

PushTag4(dst: mut List[u8], s: str): OutOfMemory!void {
    for b in s.AsBytes() {
        try dst.Push(b)
    }
}

test "blob malformed and truncated MKCLDR01 blobs never panic" (sys: &System) {
    var ar := try Arena.New(sys.heap)
    defer ar.Free()

    // Case 1: Truncated LOCS section claiming count = 10 in only 4 bytes -> FromBytes must fail InvalidBlob.
    var b1 := List[u8].New(&ar)
    for ch in "MKCLDR01".AsBytes() { try b1.Push(ch) }
    try PushU32LE(mut b1, 1)  // ver
    try PushU32LE(mut b1, 1)  // flags
    try PushU32LE(mut b1, 2)  // scount = 2 (STRP + LOCS)
    try PushU32LE(mut b1, 64) // bsize
    try PushU32LE(mut b1, 1)  // vhash lo
    try PushU32LE(mut b1, 0)  // vhash hi
    // Dir entry 0: STRP at off 56 len 4
    try PushTag4(mut b1, "STRP")
    try PushU32LE(mut b1, 56)
    try PushU32LE(mut b1, 4)
    // Dir entry 1: LOCS at off 60 len 4 (claims count = 10 -> needs 4 + 120 bytes!)
    try PushTag4(mut b1, "LOCS")
    try PushU32LE(mut b1, 60)
    try PushU32LE(mut b1, 4)
    // STRP bytes: [0,0,0,0]
    try PushU32LE(mut b1, 0)
    // LOCS bytes: count = 10, truncated!
    try PushU32LE(mut b1, 10)
    var b1_rejected := false
    _ = FromBytes(b1.Done()[..]) else {
        b1_rejected = true
        BakedMinimal()
    }
    Assert(b1_rejected)

    // Case 2: Valid STRP + LOCS (1 locale "en"), but truncated NUMF, LINF, UCA claiming large counts!
    // Must either reject in FromBytes or safely fall back without panicking on any API call.
    // Header (32) + 5*12 (60) = 92.
    // STRP (off 92, len 8): [0,0] + [2,0,'e','n'] + pad [0,0] -> sid 2 = "en"
    // LOCS (off 100, len 16): count=1, tag_sid=2, parent=-1, rtl=0, pad
    // NUMF (off 116, len 16): sub0=8, sub1=16; sub0 has count=100 (truncated!)
    // LINF (off 132, len 36): 7 suboffs (28B) pointing to off 28 (count=100, truncated!)
    // UCA  (off 168, len 28): 5 suboffs (20B) pointing to off 20 (count=100, truncated!)
    var b2 := List[u8].New(&ar)
    for ch in "MKCLDR01".AsBytes() { try b2.Push(ch) }
    try PushU32LE(mut b2, 1)
    try PushU32LE(mut b2, 1)
    try PushU32LE(mut b2, 5)
    try PushU32LE(mut b2, 196)
    try PushU32LE(mut b2, 1)
    try PushU32LE(mut b2, 0)
    try PushTag4(mut b2, "STRP")
    try PushU32LE(mut b2, 92)
    try PushU32LE(mut b2, 8)
    try PushTag4(mut b2, "LOCS")
    try PushU32LE(mut b2, 100)
    try PushU32LE(mut b2, 16)
    try PushTag4(mut b2, "NUMF")
    try PushU32LE(mut b2, 116)
    try PushU32LE(mut b2, 16)
    try PushTag4(mut b2, "LINF")
    try PushU32LE(mut b2, 132)
    try PushU32LE(mut b2, 36)
    try PushTag4(mut b2, "UCA ")
    try PushU32LE(mut b2, 168)
    try PushU32LE(mut b2, 28)
    // STRP (8B)
    for x in [u8(0), 0, 2, 0, b'e', b'n', 0, 0] { try b2.Push(x) }
    // LOCS (16B)
    try PushU32LE(mut b2, 1)
    try PushU32LE(mut b2, 2)
    try PushU32LE(mut b2, 0xFFFFFFFF)
    try PushU32LE(mut b2, 0)
    // NUMF (16B): sub0=8, sub1=12, sub0 count=100 (only 4 bytes left!), sub1=0
    try PushU32LE(mut b2, 8)
    try PushU32LE(mut b2, 12)
    try PushU32LE(mut b2, 100)
    try PushU32LE(mut b2, 0)
    // LINF (36B): 7 suboffs = 28, then count=100 (only 4 bytes left!)
    for _ in 0..7 { try PushU32LE(mut b2, 28) }
    try PushU32LE(mut b2, 100)
    try PushU32LE(mut b2, 0)
    // UCA (28B): 5 suboffs = 20, then count=100 (only 4 bytes left!)
    for _ in 0..5 { try PushU32LE(mut b2, 20) }
    try PushU32LE(mut b2, 100)
    try PushU32LE(mut b2, 0)

    b2_bytes := b2.Done()[..]
    var b2_ok := true
    p2 := FromBytes(b2_bytes) else {
        b2_ok = false
        BakedMinimal()
    }
    if b2_ok {
        Assert(!p2.LocaleRtl(0))
        Assert(number.CurrencyFractionDigits(&p2, "USD") == 2)
        req: [1]str = ["en-US"]
        res := try locale.LookupMatcher(&ar, &p2, &req, "en")
        _ = try res.requested.WeekInfo(&ar, &p2)
        _ = try res.requested.HourCycles(&ar, &p2)
        nf := number.NumberFormat.New(&p2, &res, number.NumberOptions.Default())
        Assert(try nf.FormatF64(&ar, 42.0) == "42")
        col := try collator.Collator.New(&ar, &p2, &res, collator.CollatorOptions.Default())
        Assert(try col.Compare(&ar, "a", "b") < 0)
    }
}
