// Why: ECMA-402 Intl.Locale and every Intl constructor require strict BCP-47 /
// UTS-35 Unicode Locale Identifier parsing, canonicalization, Unicode extension
// extraction (-u-*), and CLDR LikelySubtags maximize/minimize operations.
//
// What: InvalidLocale, UnicodeExt, Locale (Parse, Canonicalize, Maximize,
// Minimize, BaseName, Format, GetExt, Calendar, Collation, HourCycleStr,
// CaseFirst, Numeric, NumberingSystem, FirstDayOfWeek).
//
// How: validates RFC 5646 / UTS-35 subtag syntax, applies case normalization
// and CLDR ALIA canonical replacements, sorts variants and -u- keywords, and
// implements UTS-35 Add/Remove Likely Subtags against the MKCLDR01 LKSB table.

import blob

/// The input string is not a structurally valid BCP-47 / UTS-35 locale tag.
export error InvalidLocale

/// One Unicode extension key-value pair inside `-u-...` (e.g. `ca` -> `"gregory"`).
export plain view struct UnicodeExt {
    /// Two-character lowercase extension key (`"ca"`, `"co"`, `"hc"`, `"kf"`, `"kn"`, `"nu"`, `"fw"`, ...).
    export key: str
    /// Canonical lowercase extension value (`""` for boolean `true` key).
    export value: str
}

/// Parsed and canonicalized BCP-47 / UTS-35 Unicode Locale Identifier.
export plain view struct Locale {
    /// Canonical lowercase language subtag (e.g. `"en"`, `"zh"`, `"und"`).
    export language: str
    /// Optional Titlecase 4-letter ISO 15924 script subtag (e.g. `"Latn"`, `"Hans"`, or `""`).
    export script: str
    /// Optional UPPERCASE ISO 3166-1 alpha-2 or UN M.49 3-digit region subtag (e.g. `"US"`, `"419"`, or `""`).
    export region: str
    /// Sorted unique lowercase variant subtags (up to 8).
    export variants: []str
    /// Sorted unique `-u-` Unicode extension key-value pairs.
    export u_exts: []UnicodeExt
    /// Optional `-u-` attributes (sorted, joined by `-`, or `""`).
    export u_attrs: str
    /// Optional canonicalized `-t-...` transform extension body (excluding `t-`), or `""`.
    export transform: str
    /// Optional `-x-...` private-use subtags (excluding `x-`), or `""`.
    export private_use: str
}

IsAlpha(c: u8): bool {
    return (c >= b'a' && c <= b'z') || (c >= b'A' && c <= b'Z')
}

IsDigit(c: u8): bool {
    return c >= b'0' && c <= b'9'
}

IsAlnum(c: u8): bool {
    return IsAlpha(c) || IsDigit(c)
}

ToLowerAscii(c: u8): u8 {
    return if c >= b'A' && c <= b'Z' { c + 32 } else { c }
}

ToUpperAscii(c: u8): u8 {
    return if c >= b'a' && c <= b'z' { c - 32 } else { c }
}

AllAlpha(b: []u8): bool {
    if b.Len() == 0 {
        return false
    }
    for c in b {
        if !IsAlpha(c) {
            return false
        }
    }
    return true
}

AllDigit(b: []u8): bool {
    if b.Len() == 0 {
        return false
    }
    for c in b {
        if !IsDigit(c) {
            return false
        }
    }
    return true
}

AllAlnum(b: []u8): bool {
    if b.Len() == 0 {
        return false
    }
    for c in b {
        if !IsAlnum(c) {
            return false
        }
    }
    return true
}

IsValidVariant(b: []u8): bool {
    n := b.Len()
    if n >= 5 && n <= 8 {
        return AllAlnum(b)
    }
    if n == 4 {
        return IsDigit(b[0]) && AllAlnum(b)
    }
    return false
}

DupLower(a: &Arena, b: []u8): OutOfMemory!str from a {
    buf := try a.Slice[u8](b.Len())
    for i in 0..b.Len() {
        buf[i] = ToLowerAscii(b[i])
    }
    return str.From(buf[..]) else { "" }
}

DupUpper(a: &Arena, b: []u8): OutOfMemory!str from a {
    buf := try a.Slice[u8](b.Len())
    for i in 0..b.Len() {
        buf[i] = ToUpperAscii(b[i])
    }
    return str.From(buf[..]) else { "" }
}

DupTitle(a: &Arena, b: []u8): OutOfMemory!str from a {
    buf := try a.Slice[u8](b.Len())
    for i in 0..b.Len() {
        buf[i] = if i == 0 { ToUpperAscii(b[i]) } else { ToLowerAscii(b[i]) }
    }
    return str.From(buf[..]) else { "" }
}

EqFold(a: []u8, b: []u8): bool {
    if a.Len() != b.Len() {
        return false
    }
    for i in 0..a.Len() {
        if ToLowerAscii(a[i]) != ToLowerAscii(b[i]) {
            return false
        }
    }
    return true
}

SplitSubtags(a: &Arena, tag: str): InvalidLocale|OutOfMemory![]str from a {
    b := tag.AsBytes()
    n := b.Len()
    if n == 0 {
        fail InvalidLocale
    }
    var count := 1
    var seg_len := 0
    for i in 0..n {
        c := b[i]
        if c == b'-' || c == b'_' {
            if seg_len == 0 {
                fail InvalidLocale
            }
            count += 1
            seg_len = 0
        } else if IsAlnum(c) {
            seg_len += 1
        } else {
            fail InvalidLocale
        }
    }
    if seg_len == 0 {
        fail InvalidLocale
    }
    var out := List[str].New(a)
    var start := 0
    for i in 0..n {
        if b[i] == b'-' || b[i] == b'_' {
            try out.Push(try a.Dup(tag[start..i]))
            start = i + 1
        }
    }
    try out.Push(try a.Dup(tag[start..n]))
    return out.Done()[..]
}

// Irregular grandfathered BCP-47 tags mapped per RFC 5646 / UTS-35.
MapGrandfathered(tag: str): ?str {
    b := tag.AsBytes()
    if EqFold(b, "en-gb-oed".AsBytes()) { return some("en-GB-oxendict") }
    if EqFold(b, "i-ami".AsBytes()) { return some("ami") }
    if EqFold(b, "i-bnn".AsBytes()) { return some("bnn") }
    if EqFold(b, "i-default".AsBytes()) { return some("en-x-i-default") }
    if EqFold(b, "i-enochian".AsBytes()) { return some("und-x-i-enochian") }
    if EqFold(b, "i-hak".AsBytes()) { return some("hak") }
    if EqFold(b, "i-klingon".AsBytes()) { return some("tlh") }
    if EqFold(b, "i-lux".AsBytes()) { return some("lb") }
    if EqFold(b, "i-mingo".AsBytes()) { return some("see-x-i-mingo") }
    if EqFold(b, "i-navajo".AsBytes()) { return some("nv") }
    if EqFold(b, "i-pwn".AsBytes()) { return some("pwn") }
    if EqFold(b, "i-tao".AsBytes()) { return some("tao") }
    if EqFold(b, "i-tay".AsBytes()) { return some("tay") }
    if EqFold(b, "i-tsu".AsBytes()) { return some("tsu") }
    if EqFold(b, "sgn-be-fr".AsBytes()) { return some("sfb") }
    if EqFold(b, "sgn-be-nl".AsBytes()) { return some("vgt") }
    if EqFold(b, "sgn-ch-de".AsBytes()) { return some("sgg") }
    if EqFold(b, "art-lojban".AsBytes()) { return some("jbo") }
    if EqFold(b, "cel-gaulish".AsBytes()) { return some("xtg") }
    if EqFold(b, "no-bok".AsBytes()) { return some("nb") }
    if EqFold(b, "no-nyn".AsBytes()) { return some("nn") }
    if EqFold(b, "zh-guoyu".AsBytes()) { return some("zh") }
    if EqFold(b, "zh-hakka".AsBytes()) { return some("hak") }
    if EqFold(b, "zh-min".AsBytes()) { return some("nan-x-zh-min") }
    if EqFold(b, "zh-min-nan".AsBytes()) { return some("nan") }
    if EqFold(b, "zh-xiang".AsBytes()) { return some("hsn") }
    return none
}

CanonicalizeUValue(key: str, val: str): str {
    if key == "ca" {
        if val == "gregorian" { return "gregory" }
        if val == "ethiopic-amete-alem" { return "ethioaa" }
        if val == "islamicc" { return "islamic-civil" }
    } else if key == "co" {
        if val == "phonebook" { return "phonebk" }
        if val == "traditional" { return "trad" }
        if val == "dictionary" { return "dict" }
    } else if key == "kb" || key == "kc" || key == "kh" || key == "kk" || key == "kn" {
        if val == "true" { return "" }
    }
    return val
}

/// Parses and canonicalizes a BCP-47 / UTS-35 locale identifier string using
/// CLDR 47 alias tables from `p`.
export Locale.Parse(
    a: &Arena,
    p: &blob.Provider,
    tag: str,
): InvalidLocale|OutOfMemory!Locale from a {
    effective := MapGrandfathered(tag) else { tag }
    parts := try SplitSubtags(a, effective)
    n := parts.Len()
    var i := 0
    // Language subtag: 2..3 or 5..8 ASCII alpha (4-letter language is invalid in UTS-35).
    lb := parts[0].AsBytes()
    if !AllAlpha(lb) || lb.Len() < 2 || lb.Len() == 4 || lb.Len() > 8 {
        fail InvalidLocale
    }
    var lang := try DupLower(a, lb)
    i = 1
    // Extlang (optional 3-alpha subtag following 2..3-alpha language): map to primary language per BCP-47.
    if i < n {
        eb := parts[i].AsBytes()
        if eb.Len() == 3 && AllAlpha(eb) && lang.Len() <= 3 {
            // Standard extlang replacement (e.g. zh-yue -> yue, zh-cmn -> zh).
            el := try DupLower(a, eb)
            if el == "cmn" && lang == "zh" {
                // zh-cmn canonicalizes to zh
            } else {
                lang = el
            }
            i += 1
        }
    }
    var script := ""
    if i < n {
        sb := parts[i].AsBytes()
        if sb.Len() == 4 && AllAlpha(sb) {
            script = try DupTitle(a, sb)
            i += 1
        }
    }
    var region := ""
    if i < n {
        rb := parts[i].AsBytes()
        if (rb.Len() == 2 && AllAlpha(rb)) || (rb.Len() == 3 && AllDigit(rb)) {
            region = try DupUpper(a, rb)
            i += 1
        }
    }
    // Variants (0..8)
    var vbuf: [8]str = [""; 8]
    var vcount := 0
    for i < n && IsValidVariant(parts[i].AsBytes()) {
        lv := try DupLower(a, parts[i].AsBytes())
        // Reject duplicate variant subtags per BCP-47 / ECMA-402.
        for k in 0..vcount {
            if vbuf[k] == lv {
                fail InvalidLocale
            }
        }
        if vcount < 8 {
            vbuf[vcount] = lv
            vcount += 1
        }
        i += 1
    }
    // Sort variants lexicographically.
    for x in 1..vcount {
        key := vbuf[x]
        var j := x - 1
        for j >= 0 && blob.CompareBytes(vbuf[j].AsBytes(), key.AsBytes()) > 0 {
            vbuf[j + 1] = vbuf[j]
            j -= 1
        }
        vbuf[j + 1] = key
    }
    var variants_list := List[str].New(a)
    for k in 0..vcount {
        try variants_list.Push(vbuf[k])
    }
    variants := variants_list.Done()[..]

    // Extensions (-u-, -t-, other singletons) and private-use (-x-).
    var seen_sing: [26]bool = [false; 26]
    var u_keys: [16]UnicodeExt = [UnicodeExt(key: "", value: ""); 16]
    var u_count := 0
    var u_attrs := ""
    var transform := ""
    var priv := ""

    for i < n {
        sb := parts[i].AsBytes()
        if sb.Len() != 1 || !IsAlnum(sb[0]) {
            fail InvalidLocale
        }
        sing := ToLowerAscii(sb[0])
        if sing == b'x' {
            i += 1
            if i >= n {
                fail InvalidLocale
            }
            var t := Text.New(a)
            for j in i..n {
                if parts[j].Len() < 1 || parts[j].Len() > 8 {
                    fail InvalidLocale
                }
                if j > i {
                    try t.Push("-")
                }
                try t.Push(try DupLower(a, parts[j].AsBytes()))
            }
            priv = t.Done()
            i = n
            break
        }
        if sing < b'a' || sing > b'z' {
            fail InvalidLocale
        }
        sidx := int(sing - b'a')
        if seen_sing[sidx] {
            fail InvalidLocale
        }
        seen_sing[sidx] = true
        i += 1
        seg_start := i
        for i < n && parts[i].Len() >= 2 && parts[i].Len() <= 8 {
            i += 1
        }
        if i == seg_start {
            fail InvalidLocale
        }
        if sing == b'u' {
            var k := seg_start
            // Leading attributes (length 3..8 before first 2-char key)
            var attr_t := Text.New(a)
            for k < i && parts[k].Len() >= 3 {
                if attr_t.Len() > 0 {
                    try attr_t.Push("-")
                }
                try attr_t.Push(try DupLower(a, parts[k].AsBytes()))
                k += 1
            }
            u_attrs = attr_t.Done()
            for k < i {
                if parts[k].Len() != 2 {
                    fail InvalidLocale
                }
                ek := try DupLower(a, parts[k].AsBytes())
                k += 1
                var vt := Text.New(a)
                for k < i && parts[k].Len() >= 3 {
                    if vt.Len() > 0 {
                        try vt.Push("-")
                    }
                    try vt.Push(try DupLower(a, parts[k].AsBytes()))
                    k += 1
                }
                ev := CanonicalizeUValue(ek, vt.Done())
                var dup := false
                for e in 0..u_count {
                    if u_keys[e].key == ek {
                        dup = true
                        break
                    }
                }
                if !dup && u_count < 16 {
                    u_keys[u_count] = UnicodeExt(key: ek, value: ev)
                    u_count += 1
                }
            }
        } else if sing == b't' {
            var tt := Text.New(a)
            for k in seg_start..i {
                if k > seg_start {
                    try tt.Push("-")
                }
                try tt.Push(try DupLower(a, parts[k].AsBytes()))
            }
            transform = tt.Done()
        }
    }

    // Sort -u- extension keys lexicographically.
    for x in 1..u_count {
        key := u_keys[x]
        var j := x - 1
        for j >= 0 && blob.CompareBytes(u_keys[j].key.AsBytes(), key.key.AsBytes()) > 0 {
            u_keys[j + 1] = u_keys[j]
            j -= 1
        }
        u_keys[j + 1] = key
    }
    var u_exts_list := List[UnicodeExt].New(a)
    for k in 0..u_count {
        try u_exts_list.Push(u_keys[k])
    }
    u_exts := u_exts_list.Done()[..]

    var loc := Locale(
        language: lang,
        script,
        region,
        variants,
        u_exts,
        u_attrs,
        transform,
        private_use: priv,
    )
    return try loc.Canonicalize(a, p)
}

CloneStrSlice(a: &Arena, xs: []str): OutOfMemory![]str from a {
    var out := List[str].New(a)
    for s in xs {
        try out.Push(try a.Dup(s))
    }
    return out.Done()[..]
}

CloneExtSlice(a: &Arena, xs: []UnicodeExt): OutOfMemory![]UnicodeExt from a {
    var out := List[UnicodeExt].New(a)
    for e in xs {
        try out.Push(UnicodeExt(key: try a.Dup(e.key), value: try a.Dup(e.value)))
    }
    return out.Done()[..]
}

// Applies CLDR ALIA language, script, region, and variant replacements.
export Locale.Canonicalize(&self, a: &Arena, p: &blob.Provider): OutOfMemory!Locale from a {
    var lang := self.language
    var script := self.script
    var region := self.region
    if p.alia.Len() >= 24 {
        off_lang := blob.SubOff(p.alia, 0)
        off_script := blob.SubOff(p.alia, 1)
        off_region := blob.SubOff(p.alia, 2)
        // Try language-region replacement first (e.g. sh-BA -> sr-Latn-BA, zh-TW etc.)
        if region.Len() > 0 {
            var lr := Text.New(a)
            try lr.Push(lang)
            try lr.Push("-")
            try lr.Push(region)
            if sid := p.KvLookup(p.alia, off_lang, lr.Str().AsBytes()) {
                rep := try a.Dup(p.Str(sid))
                return try ApplyAliasRep(a, self, rep)
            }
        }
        if sid := p.KvLookup(p.alia, off_lang, lang.AsBytes()) {
            rep := try a.Dup(p.Str(sid))
            return try ApplyAliasRep(a, self, rep)
        }
        if script.Len() > 0 {
            if sid := p.KvLookup(p.alia, off_script, script.AsBytes()) {
                script = try a.Dup(p.Str(sid))
            }
        }
        if region.Len() > 0 {
            if sid := p.KvLookup(p.alia, off_region, region.AsBytes()) {
                rep := p.Str(sid)
                // Territory aliases with multiple space-separated replacements pick the first.
                rb := rep.AsBytes()
                var sp := rb.Len()
                for k in 0..rb.Len() {
                    if rb[k] == b' ' {
                        sp = k
                        break
                    }
                }
                region = try a.Dup(rep[0..sp])
            }
        }
    }
    return Locale(
        language: try a.Dup(lang),
        script: try a.Dup(script),
        region: try a.Dup(region),
        variants: try CloneStrSlice(a, self.variants),
        u_exts: try CloneExtSlice(a, self.u_exts),
        u_attrs: try a.Dup(self.u_attrs),
        transform: try a.Dup(self.transform),
        private_use: try a.Dup(self.private_use),
    )
}

ApplyAliasRep(a: &Arena, orig: &Locale, rep: str): OutOfMemory!Locale from a {
    var lang := orig.language
    var script := orig.script
    var region := orig.region
    b := rep.AsBytes()
    var start := 0
    var part_idx := 0
    for i in 0..b.Len() + 1 {
        if i == b.Len() || b[i] == b'-' {
            seg := rep[start..i]
            if part_idx == 0 {
                lang = try a.Dup(seg)
            } else if seg.Len() == 4 && AllAlpha(seg.AsBytes()) {
                if script.Len() == 0 {
                    script = try DupTitle(a, seg.AsBytes())
                }
            } else if (seg.Len() == 2 && AllAlpha(seg.AsBytes())) || (seg.Len() == 3 && AllDigit(seg.AsBytes())) {
                if region.Len() == 0 {
                    region = try DupUpper(a, seg.AsBytes())
                }
            }
            part_idx += 1
            start = i + 1
        }
    }
    return Locale(
        language: try a.Dup(lang),
        script: try a.Dup(script),
        region: try a.Dup(region),
        variants: try CloneStrSlice(a, orig.variants),
        u_exts: try CloneExtSlice(a, orig.u_exts),
        u_attrs: try a.Dup(orig.u_attrs),
        transform: try a.Dup(orig.transform),
        private_use: try a.Dup(orig.private_use),
    )
}

SplitTriple(s: str): (lang: str, script: str, region: str) from s {
    b := s.AsBytes()
    var lang := ""
    var script := ""
    var region := ""
    var start := 0
    var idx := 0
    for i in 0..b.Len() + 1 {
        if i == b.Len() || b[i] == b'-' {
            seg := s[start..i]
            if idx == 0 {
                lang = seg
            } else if seg.Len() == 4 && AllAlpha(seg.AsBytes()) {
                script = seg
            } else if seg.Len() == 2 || seg.Len() == 3 {
                region = seg
            }
            idx += 1
            start = i + 1
        }
    }
    return (lang, script, region)
}

LookupLikely(
    a: &Arena,
    p: &blob.Provider,
    lang: str,
    script: str,
    region: str,
): OutOfMemory!?str from p {
    if p.lksb.Len() < 4 {
        return none
    }
    // UTS-35 lookup order:
    // 1. lang-script-region, 2. lang-region, 3. lang-script, 4. lang, 5. und-script-region, 6. und-script, 7. und-region, 8. und
    var key := Text.New(a)
    if lang.Len() > 0 && lang != "und" {
        if script.Len() > 0 && region.Len() > 0 {
            key.Clear()
            try key.Push(lang)
            try key.Push("-")
            try key.Push(script)
            try key.Push("-")
            try key.Push(region)
            if sid := p.KvLookup(p.lksb, 0, key.Str().AsBytes()) {
                return some(p.Str(sid))
            }
        }
        if region.Len() > 0 {
            key.Clear()
            try key.Push(lang)
            try key.Push("-")
            try key.Push(region)
            if sid := p.KvLookup(p.lksb, 0, key.Str().AsBytes()) {
                return some(p.Str(sid))
            }
        }
        if script.Len() > 0 {
            key.Clear()
            try key.Push(lang)
            try key.Push("-")
            try key.Push(script)
            if sid := p.KvLookup(p.lksb, 0, key.Str().AsBytes()) {
                return some(p.Str(sid))
            }
        }
        if sid := p.KvLookup(p.lksb, 0, lang.AsBytes()) {
            return some(p.Str(sid))
        }
    }
    if script.Len() > 0 && region.Len() > 0 {
        key.Clear()
        try key.Push("und-")
        try key.Push(script)
        try key.Push("-")
        try key.Push(region)
        if sid := p.KvLookup(p.lksb, 0, key.Str().AsBytes()) {
            return some(p.Str(sid))
        }
    }
    if script.Len() > 0 {
        key.Clear()
        try key.Push("und-")
        try key.Push(script)
        if sid := p.KvLookup(p.lksb, 0, key.Str().AsBytes()) {
            return some(p.Str(sid))
        }
    }
    if region.Len() > 0 {
        key.Clear()
        try key.Push("und-")
        try key.Push(region)
        if sid := p.KvLookup(p.lksb, 0, key.Str().AsBytes()) {
            return some(p.Str(sid))
        }
    }
    if sid := p.KvLookup(p.lksb, 0, "und".AsBytes()) {
        return some(p.Str(sid))
    }
    return none
}

/// Applies UTS-35 Add Likely Subtags (`Intl.Locale.prototype.maximize()`),
/// filling missing language, script, and region subtags from `LKSB`.
export Locale.Maximize(&self, a: &Arena, p: &blob.Provider): OutOfMemory!Locale from a {
    if self.language.Len() > 0 && self.language != "und" && self.script.Len() > 0 && self.region.Len() > 0 {
        return Locale(
            language: try a.Dup(self.language),
            script: try a.Dup(self.script),
            region: try a.Dup(self.region),
            variants: try CloneStrSlice(a, self.variants),
            u_exts: try CloneExtSlice(a, self.u_exts),
            u_attrs: try a.Dup(self.u_attrs),
            transform: try a.Dup(self.transform),
            private_use: try a.Dup(self.private_use),
        )
    }
    var lang := self.language
    var script := self.script
    var region := self.region
    if match_str := try LookupLikely(a, p, lang, script, region) {
        tr := SplitTriple(match_str)
        if lang.Len() == 0 || lang == "und" {
            lang = try a.Dup(tr.lang)
        } else {
            lang = try a.Dup(lang)
        }
        if script.Len() == 0 {
            script = try a.Dup(tr.script)
        } else {
            script = try a.Dup(script)
        }
        if region.Len() == 0 {
            region = try a.Dup(tr.region)
        } else {
            region = try a.Dup(region)
        }
    } else {
        lang = try a.Dup(lang)
        script = try a.Dup(script)
        region = try a.Dup(region)
    }
    return Locale(
        language: lang,
        script,
        region,
        variants: try CloneStrSlice(a, self.variants),
        u_exts: try CloneExtSlice(a, self.u_exts),
        u_attrs: try a.Dup(self.u_attrs),
        transform: try a.Dup(self.transform),
        private_use: try a.Dup(self.private_use),
    )
}

/// Applies UTS-35 Remove Likely Subtags (`Intl.Locale.prototype.minimize()`),
/// stripping redundant script and region subtags while preserving maximize equivalence.
export Locale.Minimize(&self, a: &Arena, p: &blob.Provider): OutOfMemory!Locale from a {
    maxed := try self.Maximize(a, p)
    // Candidate 1: lang only
    c1 := Locale(
        language: maxed.language,
        script: "",
        region: "",
        variants: maxed.variants,
        u_exts: maxed.u_exts,
        u_attrs: maxed.u_attrs,
        transform: maxed.transform,
        private_use: maxed.private_use,
    )
    m1 := try c1.Maximize(a, p)
    if m1.language == maxed.language && m1.script == maxed.script && m1.region == maxed.region {
        return c1
    }
    // Candidate 2: lang-region
    c2 := Locale(
        language: maxed.language,
        script: "",
        region: maxed.region,
        variants: maxed.variants,
        u_exts: maxed.u_exts,
        u_attrs: maxed.u_attrs,
        transform: maxed.transform,
        private_use: maxed.private_use,
    )
    m2 := try c2.Maximize(a, p)
    if m2.language == maxed.language && m2.script == maxed.script && m2.region == maxed.region {
        return c2
    }
    // Candidate 3: lang-script
    c3 := Locale(
        language: maxed.language,
        script: maxed.script,
        region: "",
        variants: maxed.variants,
        u_exts: maxed.u_exts,
        u_attrs: maxed.u_attrs,
        transform: maxed.transform,
        private_use: maxed.private_use,
    )
    m3 := try c3.Maximize(a, p)
    if m3.language == maxed.language && m3.script == maxed.script && m3.region == maxed.region {
        return c3
    }
    return maxed
}

/// Formats the base locale name (`language[-script][-region][-variant...]`),
/// excluding `-u-`, `-t-`, and `-x-` extensions.
export Locale.BaseName(&self, a: &Arena): OutOfMemory!str from a {
    var t := Text.New(a)
    try t.Push(self.language)
    if self.script.Len() > 0 {
        try t.Push("-")
        try t.Push(self.script)
    }
    if self.region.Len() > 0 {
        try t.Push("-")
        try t.Push(self.region)
    }
    for v in self.variants {
        try t.Push("-")
        try t.Push(v)
    }
    return t.Done()
}

/// Formats the complete canonical BCP-47 / UTS-35 locale identifier string.
export Locale.Format(&self, a: &Arena): OutOfMemory!str from a {
    var t := Text.New(a)
    try t.Push(try self.BaseName(a))
    if self.transform.Len() > 0 {
        try t.Push("-t-")
        try t.Push(self.transform)
    }
    if self.u_attrs.Len() > 0 || self.u_exts.Len() > 0 {
        try t.Push("-u")
        if self.u_attrs.Len() > 0 {
            try t.Push("-")
            try t.Push(self.u_attrs)
        }
        for e in self.u_exts {
            try t.Push("-")
            try t.Push(e.key)
            if e.value.Len() > 0 {
                try t.Push("-")
                try t.Push(e.value)
            }
        }
    }
    if self.private_use.Len() > 0 {
        try t.Push("-x-")
        try t.Push(self.private_use)
    }
    return t.Done()
}

/// Looks up `-u-` extension key `key` (e.g. `"ca"`, `"nu"`, `"hc"`, `"kn"`),
/// returning `some(value)` (`""` for boolean `true`) or `none`.
export Locale.GetExt(&self, key: str): ?str from self {
    for e in self.u_exts {
        if e.key == key {
            return some(e.value)
        }
    }
    return none
}

/// Returns the `-u-ca-` calendar extension if present.
export Locale.Calendar(&self): ?str from self {
    return self.GetExt("ca")
}

/// Returns the `-u-co-` collation extension if present.
export Locale.Collation(&self): ?str from self {
    return self.GetExt("co")
}

/// Returns the `-u-hc-` hour cycle extension if present (`"h11"`, `"h12"`, `"h23"`, `"h24"`).
export Locale.HourCycleStr(&self): ?str from self {
    return self.GetExt("hc")
}

/// Returns the `-u-kf-` caseFirst extension if present (`"upper"`, `"lower"`, `"false"`).
export Locale.CaseFirst(&self): ?str from self {
    return self.GetExt("kf")
}

/// Returns whether `-u-kn` numeric collation is enabled (`true` for `-u-kn` or `-u-kn-true`).
export Locale.Numeric(&self): bool {
    if v := self.GetExt("kn") {
        return v == "" || v == "true"
    }
    return false
}

/// Returns the `-u-nu-` numbering system extension if present.
export Locale.NumberingSystem(&self): ?str from self {
    return self.GetExt("nu")
}

/// Returns the `-u-fw-` first-day-of-week override if present (`"mon"`..`"sun"`).
export Locale.FirstDayOfWeek(&self): ?str from self {
    return self.GetExt("fw")
}
