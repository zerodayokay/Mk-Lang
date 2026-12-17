// Why: every ECMA-402 constructor resolves a requested locale list against
// available CLDR locales using either LookupMatcher (RFC 4647 fallback) or
// BestFitMatcher (maximized likely-subtag distance scoring).
//
// What: MatcherKind, ResolvedLocale, LookupMatcher, BestFitMatcher,
// SupportedLocales, ResolveLocale, and ResolveLocaleIndex.
//
// How: parses requested tags, performs subtag truncation for Lookup and
// language/script/region distance scoring for BestFit against LOCS in Provider.

import blob

/// Locale negotiation algorithm per ECMA-402 `localeMatcher` option.
export enum MatcherKind {
    Lookup
    BestFit
}

/// Outcome of resolving a requested locale list against a `blob.Provider`.
export plain view struct ResolvedLocale {
    /// Matched locale index in `Provider.locs` (`0..LocaleCount()-1`).
    export locale_idx: int
    /// Canonical matched data locale tag (e.g. `"en-GB"`, `"zh-Hant"`).
    export data_locale: str
    /// Parsed winning requested locale (retaining its `-u-` Unicode extensions).
    export requested: Locale
}

/// Finds the best matching locale index in `p` for a single parsed `Locale`
/// using RFC 4647 fallback + maximized script matching.
export ResolveLocaleIndex(a: &Arena, p: &blob.Provider, loc: &Locale): OutOfMemory!int {
    // 1. Exact base name match (lang-script-region -> lang-script -> lang-region -> lang)
    base := try loc.BaseName(a)
    var idx := p.FindLocale(base.AsBytes())
    if idx >= 0 {
        return idx
    }
    if loc.script.Len() > 0 && loc.region.Len() > 0 {
        var t := Text.New(a)
        try t.Push(loc.language)
        try t.Push("-")
        try t.Push(loc.script)
        idx = p.FindLocale(t.Str().AsBytes())
        if idx >= 0 {
            return idx
        }
    }
    if loc.region.Len() > 0 {
        var t := Text.New(a)
        try t.Push(loc.language)
        try t.Push("-")
        try t.Push(loc.region)
        idx = p.FindLocale(t.Str().AsBytes())
        if idx >= 0 {
            return idx
        }
        // Check maximized script (e.g. zh-TW -> zh-Hant-TW -> zh-Hant)
        maxed := try loc.Maximize(a, p)
        t.Clear()
        try t.Push(maxed.language)
        try t.Push("-")
        try t.Push(maxed.script)
        try t.Push("-")
        try t.Push(maxed.region)
        idx = p.FindLocale(t.Str().AsBytes())
        if idx >= 0 {
            return idx
        }
        t.Clear()
        try t.Push(maxed.language)
        try t.Push("-")
        try t.Push(maxed.script)
        idx = p.FindLocale(t.Str().AsBytes())
        if idx >= 0 {
            return idx
        }
    }
    if loc.script.Len() > 0 {
        var t := Text.New(a)
        try t.Push(loc.language)
        try t.Push("-")
        try t.Push(loc.script)
        idx = p.FindLocale(t.Str().AsBytes())
        if idx >= 0 {
            return idx
        }
    }
    idx = p.FindLocale(loc.language.AsBytes())
    if idx >= 0 {
        return idx
    }
    return DefaultUndIdx(p)
}

DefaultUndIdx(p: &blob.Provider): int {
    idx := p.FindLocale("en".AsBytes())
    if idx >= 0 {
        return idx
    }
    u := p.FindLocale("und".AsBytes())
    return if u >= 0 { u } else { 0 }
}

// RFC 4647 Lookup: strips right-most subtags until an available locale matches.
LookupSingle(a: &Arena, p: &blob.Provider, loc: &Locale): OutOfMemory!int {
    base := try loc.BaseName(a)
    var cur := base
    for {
        idx := p.FindLocale(cur.AsBytes())
        if idx >= 0 {
            return idx
        }
        b := cur.AsBytes()
        var dash := -1
        for i in 0..b.Len() {
            if b[i] == b'-' {
                dash = i
            }
        }
        if dash < 0 {
            break
        }
        cur = cur[0..dash]
    }
    return -1
}

// BestFit distance score between two maximized locales (lower is better; >= 100 = no match).
BestFitDistance(req: &Locale, cand: &Locale): int {
    if req.language != cand.language {
        // Closely related languages (nb <-> no)
        if (req.language == "no" && cand.language == "nb") || (req.language == "nb" && cand.language == "no") {
            return 2
        }
        return 100
    }
    if req.script != cand.script {
        return 50
    }
    if req.region != cand.region {
        return 5
    }
    return 0
}

BestFitSingle(a: &Arena, p: &blob.Provider, loc: &Locale): OutOfMemory!int {
    // Fast path: direct resolution via base + maximized script/region.
    exact := try LookupSingle(a, p, loc)
    if exact >= 0 && loc.region.Len() == 0 && loc.script.Len() == 0 {
        return exact
    }
    maxed := try loc.Maximize(a, p)
    // Try maxed lang-script-region, lang-script, lang-region before scanning.
    var best_idx := -1
    var best_dist := 100
    n := p.LocaleCount()
    for i in 0..n {
        tag := p.LocaleTag(i)
        if tag == "und" {
            continue
        }
        // Quick first-byte filter (except nb/no).
        tb := tag.AsBytes()
        lb := maxed.language.AsBytes()
        if tb.Len() > 0 && lb.Len() > 0 && tb[0] != lb[0] {
            continue
        }
        cand := Locale.Parse(a, p, tag) else e {
            match e {
                InvalidLocale { continue }
                OutOfMemory { fail OutOfMemory }
            }
        }
        cmax := try cand.Maximize(a, p)
        d := BestFitDistance(&maxed, &cmax)
        if d < best_dist {
            best_dist = d
            best_idx = i
            if d == 0 {
                break
            }
        }
    }
    return best_idx
}

/// ECMA-402 `LookupMatcher`: finds the first requested tag matching a supported
/// locale in `p` via RFC 4647 truncation, falling back to `default_locale`.
export LookupMatcher(
    a: &Arena,
    p: &blob.Provider,
    requested: []str,
    default_locale: str,
): InvalidLocale|OutOfMemory!ResolvedLocale from a {
    for tag in requested {
        loc := try Locale.Parse(a, p, tag)
        idx := try LookupSingle(a, p, &loc)
        if idx >= 0 {
            return ResolvedLocale(
                locale_idx: idx,
                data_locale: try a.Dup(p.LocaleTag(idx)),
                requested: loc,
            )
        }
    }
    def := Locale.Parse(a, p, default_locale) else e {
        match e {
            InvalidLocale { try Locale.Parse(a, p, "en") }
            OutOfMemory { fail OutOfMemory }
        }
    }
    didx := try ResolveLocaleIndex(a, p, &def)
    return ResolvedLocale(
        locale_idx: didx,
        data_locale: try a.Dup(p.LocaleTag(didx)),
        requested: def,
    )
}

/// ECMA-402 `BestFitMatcher`: finds the closest supported locale in `p` using
/// maximized likely-subtag language/script/region distance scoring.
export BestFitMatcher(
    a: &Arena,
    p: &blob.Provider,
    requested: []str,
    default_locale: str,
): InvalidLocale|OutOfMemory!ResolvedLocale from a {
    for tag in requested {
        loc := try Locale.Parse(a, p, tag)
        idx := try BestFitSingle(a, p, &loc)
        if idx >= 0 {
            return ResolvedLocale(
                locale_idx: idx,
                data_locale: try a.Dup(p.LocaleTag(idx)),
                requested: loc,
            )
        }
    }
    def := Locale.Parse(a, p, default_locale) else e {
        match e {
            InvalidLocale { try Locale.Parse(a, p, "en") }
            OutOfMemory { fail OutOfMemory }
        }
    }
    didx := try ResolveLocaleIndex(a, p, &def)
    return ResolvedLocale(
        locale_idx: didx,
        data_locale: try a.Dup(p.LocaleTag(didx)),
        requested: def,
    )
}

/// Resolves `requested` using `matcher` (`Lookup` or `BestFit`).
export ResolveLocale(
    a: &Arena,
    p: &blob.Provider,
    requested: []str,
    matcher: MatcherKind,
    default_locale: str,
): InvalidLocale|OutOfMemory!ResolvedLocale from a {
    return match matcher {
        .Lookup { try LookupMatcher(a, p, requested, default_locale) }
        .BestFit { try BestFitMatcher(a, p, requested, default_locale) }
    }
}

/// ECMA-402 `SupportedLocales`: filters `requested` to canonical tags supported
/// by `p` under `matcher`.
export SupportedLocales(
    a: &Arena,
    p: &blob.Provider,
    requested: []str,
    matcher: MatcherKind,
): InvalidLocale|OutOfMemory![]str from a {
    var out := List[str].New(a)
    for tag in requested {
        loc := try Locale.Parse(a, p, tag)
        idx := match matcher {
            .Lookup { try LookupSingle(a, p, &loc) }
            .BestFit { try BestFitSingle(a, p, &loc) }
        }
        if idx >= 0 {
            canon := try loc.Format(a)
            var seen := false
            cur := out.Items()
            for k in 0..cur.Len() {
                if cur[k] == canon {
                    seen = true
                    break
                }
            }
            if !seen {
                try out.Push(canon)
            }
        }
    }
    return out.Done()[..]
}
