// Why: ECMA-402 Intl.DisplayNames v2 translates language, region, script,
// currency, calendar, and dateTimeField codes into localized display names.
//
// What: DisplayType, DisplayStyle, FallbackMode, LanguageDisplay, DisplayNames
// (New, Of).
//
// How: binary-searches the 6 packed sorted KV subtables inside Provider.disp
// with CLDR parent locale inheritance, supporting composite dialect/standard
// language display (e.g. "en-US" -> "American English" or "English (United States)").

import blob
import locale

/// ECMA-402 `DisplayNames` `type`.
export enum DisplayType {
    Language
    Region
    Script
    Currency
    Calendar
    DateTimeField
}

/// ECMA-402 `DisplayNames` `style`.
export enum DisplayStyle {
    Long
    Short
    Narrow
}

/// ECMA-402 `DisplayNames` `fallback`.
export enum FallbackMode {
    Code
    None
}

/// ECMA-402 v2 `DisplayNames` `languageDisplay`.
export enum LanguageDisplay {
    Dialect
    Standard
}

/// Resolved ECMA-402 v2 `Intl.DisplayNames`.
export plain view struct DisplayNames {
    prov: &blob.Provider
    locale_idx: int
    kind: DisplayType
    style: DisplayStyle
    fallback: FallbackMode
    lang_display: LanguageDisplay
}

/// Constructs a `DisplayNames` instance for `res`.
export DisplayNames.New(
    p: &blob.Provider,
    res: &locale.ResolvedLocale,
    kind: DisplayType,
    style: DisplayStyle,
    fallback: FallbackMode,
    lang_display: LanguageDisplay,
): DisplayNames from p {
    return DisplayNames(
        prov: p,
        locale_idx: res.locale_idx,
        kind,
        style,
        fallback,
        lang_display,
    )
}

LookupDispSlot(p: &blob.Provider, start_idx: int, slot: int, key: []u8): ?str from p {
    if p.disp.Len() < p.LocaleCount() * 4 {
        return none
    }
    var cur := start_idx
    for cur >= 0 {
        roff := int(blob.U32(p.disp, cur * 4))
        if roff != 0 && roff + 24 <= p.disp.Len() {
            sub_rel := int(blob.U32(p.disp, roff + slot * 4))
            if sid := p.KvLookup(p.disp, roff + sub_rel, key) {
                s := p.Str(sid)
                if s.Len() > 0 {
                    return some(s)
                }
            }
        }
        cur = p.ParentOf(cur)
    }
    return none
}

/// Looks up the localized display name of `code` per ECMA-402 `DisplayNames.prototype.of(code)`.
/// Returns `none` only when `fallback == FallbackMode.None` and no name exists.
export DisplayNames.Of(&self, a: &Arena, code: str): OutOfMemory!?str from a {
    if code.Len() == 0 {
        return none
    }
    match self.kind {
        .Language {
            loc := locale.Locale.Parse(a, self.prov, code) else e {
                match e {
                    locale.InvalidLocale {
                        return if self.fallback == FallbackMode.Code {
                            some(try a.Dup(code))
                        } else {
                            none
                        }
                    }
                    OutOfMemory { fail OutOfMemory }
                }
            }
            base := try loc.BaseName(a)
            if self.lang_display == LanguageDisplay.Dialect {
                if exact := LookupDispSlot(self.prov, self.locale_idx, 0, base.AsBytes()) {
                    return some(try a.Dup(exact))
                }
            }
            // Compose: base language + optional (Script, Region).
            lang_name := LookupDispSlot(
                self.prov,
                self.locale_idx,
                0,
                loc.language.AsBytes(),
            ) else { "" }
            if lang_name.Len() == 0 {
                return if self.fallback == FallbackMode.Code { some(try a.Dup(base)) } else { none }
            }
            if loc.script.Len() == 0 && loc.region.Len() == 0 {
                return some(try a.Dup(lang_name))
            }
            var t := Text.New(a)
            try t.Push(lang_name)
            try t.Push(" (")
            var need_comma := false
            if loc.script.Len() > 0 {
                sn := LookupDispSlot(
                    self.prov,
                    self.locale_idx,
                    1,
                    loc.script.AsBytes(),
                ) else { loc.script }
                try t.Push(sn)
                need_comma = true
            }
            if loc.region.Len() > 0 {
                if need_comma {
                    try t.Push(", ")
                }
                rn := LookupDispSlot(
                    self.prov,
                    self.locale_idx,
                    2,
                    loc.region.AsBytes(),
                ) else { loc.region }
                try t.Push(rn)
            }
            try t.Push(")")
            return some(t.Done())
        }
        .Script {
            // Normalize Titlecase for ISO 15924 lookup.
            b := code.AsBytes()
            if b.Len() == 4 {
                buf := try a.Slice[u8](4)
                for i in 0..4 {
                    c := b[i]
                    buf[i] = if i == 0 {
                        if c >= b'a' && c <= b'z' { c - 32 } else { c }
                    } else {
                        if c >= b'A' && c <= b'Z' { c + 32 } else { c }
                    }
                }
                if s := LookupDispSlot(self.prov, self.locale_idx, 1, buf[..]) {
                    return some(try a.Dup(s))
                }
            }
            return if self.fallback == FallbackMode.Code { some(try a.Dup(code)) } else { none }
        }
        .Region {
            b := code.AsBytes()
            buf := try a.Slice[u8](b.Len())
            for i in 0..b.Len() {
                c := b[i]
                buf[i] = if c >= b'a' && c <= b'z' { c - 32 } else { c }
            }
            if s := LookupDispSlot(self.prov, self.locale_idx, 2, buf[..]) {
                return some(try a.Dup(s))
            }
            return if self.fallback == FallbackMode.Code { some(try a.Dup(code)) } else { none }
        }
        .Currency {
            b := code.AsBytes()
            buf := try a.Slice[u8](b.Len())
            for i in 0..b.Len() {
                c := b[i]
                buf[i] = if c >= b'a' && c <= b'z' { c - 32 } else { c }
            }
            if s := LookupDispSlot(self.prov, self.locale_idx, 3, buf[..]) {
                return some(try a.Dup(s))
            }
            return if self.fallback == FallbackMode.Code { some(try a.Dup(code)) } else { none }
        }
        .Calendar {
            var key := code
            if code == "gregorian" {
                key = "gregory"
            } else if code == "islamicc" {
                key = "islamic-civil"
            } else if code == "ethiopic-amete-alem" {
                key = "ethioaa"
            }
            if s := LookupDispSlot(self.prov, self.locale_idx, 4, key.AsBytes()) {
                return some(try a.Dup(s))
            }
            return if self.fallback == FallbackMode.Code { some(try a.Dup(key)) } else { none }
        }
        .DateTimeField {
            if s := LookupDispSlot(self.prov, self.locale_idx, 5, code.AsBytes()) {
                return some(try a.Dup(s))
            }
            return if self.fallback == FallbackMode.Code { some(try a.Dup(code)) } else { none }
        }
    }
}
