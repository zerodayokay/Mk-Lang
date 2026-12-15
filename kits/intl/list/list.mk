// Why: ECMA-402 Intl.ListFormat joins locale-sensitive conjunction, disjunction,
// and unit lists ("A, B, and C", "A or B", "1 hr, 2 min") and exposes
// formatToParts for DurationFormat and JS callers.
//
// What: ListType, ListStyle, ListPartKind, ListPart, ListFormat (New, Format,
// FormatToParts).
//
// How: resolves CLDR 47 listPatterns (start/middle/end/pair2) from Provider.list_sec
// with parent locale fallback and expands {0}/{1} placeholders cleanly.

import blob
import locale

/// ECMA-402 `ListFormat` `type`.
export enum ListType {
    Conjunction
    Disjunction
    Unit
}

/// ECMA-402 `ListFormat` `style`.
export enum ListStyle {
    Long
    Short
    Narrow
}

/// Part kind emitted by `ListFormat.FormatToParts`.
export enum ListPartKind {
    Element
    Literal
}

/// Returns `"element"` or `"literal"`.
export ListPartKind.Str(self): str {
    return match self {
        .Element { "element" }
        .Literal { "literal" }
    }
}

/// One part emitted by `ListFormat.FormatToParts`.
export plain view struct ListPart {
    export kind: ListPartKind
    export value: str
}

/// Resolved ECMA-402 `Intl.ListFormat`.
export plain view struct ListFormat {
    start_pat: str
    mid_pat: str
    end_pat: str
    pair_pat: str
}

/// Constructs a `ListFormat` for `res`, `kind`, and `style`.
export ListFormat.New(p: &blob.Provider, res: &locale.ResolvedLocale, kind: ListType, style: ListStyle): ListFormat from p {
    tidx := match kind {
        .Conjunction { 0 }
        .Disjunction { 3 }
        .Unit { 6 }
    }
    sidx := match style {
        .Long { 0 }
        .Short { 1 }
        .Narrow { 2 }
    }
    slot := tidx + sidx
    var start_pat := "{0}, {1}"
    var mid_pat := "{0}, {1}"
    var end_pat := "{0}, {1}"
    var pair_pat := "{0}, {1}"
    if p.list_sec.Len() >= p.LocaleCount() * 4 {
        var cur := res.locale_idx
        for cur >= 0 {
            roff := int(blob.U32(p.list_sec, cur * 4))
            if roff != 0 && roff + 9 * 16 <= p.list_sec.Len() {
                base := roff + slot * 16
                s0 := p.Str(blob.U32(p.list_sec, base))
                s1 := p.Str(blob.U32(p.list_sec, base + 4))
                s2 := p.Str(blob.U32(p.list_sec, base + 8))
                s3 := p.Str(blob.U32(p.list_sec, base + 12))
                if s0.Len() > 0 { start_pat = s0 }
                if s1.Len() > 0 { mid_pat = s1 }
                if s2.Len() > 0 { end_pat = s2 }
                if s3.Len() > 0 { pair_pat = s3 }
                if s0.Len() > 0 && s2.Len() > 0 {
                    break
                }
            }
            cur = p.ParentOf(cur)
        }
    }
    return ListFormat(start_pat: start_pat, mid_pat: mid_pat, end_pat: end_pat, pair_pat: pair_pat)
}

// Finds byte offsets of "{0}" and "{1}" in a binary list pattern and extracts
// (before0, between01, after1).
SplitBinaryPattern(pat: str): (pre: str, mid: str, post: str) from pat {
    b := pat.AsBytes()
    var p0 := -1
    var p1 := -1
    for i in 0..b.Len() - 2 {
        if b[i] == b'{' && b[i + 2] == b'}' {
            if b[i + 1] == b'0' && p0 < 0 {
                p0 = i
            } else if b[i + 1] == b'1' && p1 < 0 {
                p1 = i
            }
        }
    }
    if p0 >= 0 && p1 >= p0 + 3 {
        return (pre: pat[0..p0], mid: pat[p0 + 3..p1], post: pat[p1 + 3..b.Len()])
    }
    return (pre: "", mid: ", ", post: "")
}

/// Formats `items` into structured `ListPart` tokens (`formatToParts`).
export ListFormat.FormatToParts(&self, a: &Arena, items: []str): OutOfMemory![]ListPart from a {
    var out := List[ListPart].New(a)
    n := items.Len()
    if n == 0 {
        return out.Done()[..]
    }
    if n == 1 {
        try out.Push(ListPart(kind: ListPartKind.Element, value: try a.Dup(items[0])))
        return out.Done()[..]
    }
    if n == 2 {
        sp := SplitBinaryPattern(self.pair_pat)
        if sp.pre.Len() > 0 {
            try out.Push(ListPart(kind: ListPartKind.Literal, value: try a.Dup(sp.pre)))
        }
        try out.Push(ListPart(kind: ListPartKind.Element, value: try a.Dup(items[0])))
        if sp.mid.Len() > 0 {
            try out.Push(ListPart(kind: ListPartKind.Literal, value: try a.Dup(sp.mid)))
        }
        try out.Push(ListPart(kind: ListPartKind.Element, value: try a.Dup(items[1])))
        if sp.post.Len() > 0 {
            try out.Push(ListPart(kind: ListPartKind.Literal, value: try a.Dup(sp.post)))
        }
        return out.Done()[..]
    }
    // n >= 3: start pattern on [0], middle pattern on [1..n-2], end pattern before [n-1].
    s_sp := SplitBinaryPattern(self.start_pat)
    m_sp := SplitBinaryPattern(self.mid_pat)
    e_sp := SplitBinaryPattern(self.end_pat)
    if s_sp.pre.Len() > 0 {
        try out.Push(ListPart(kind: ListPartKind.Literal, value: try a.Dup(s_sp.pre)))
    }
    try out.Push(ListPart(kind: ListPartKind.Element, value: try a.Dup(items[0])))
    if s_sp.mid.Len() > 0 {
        try out.Push(ListPart(kind: ListPartKind.Literal, value: try a.Dup(s_sp.mid)))
    }
    for i in 1..n - 1 {
        try out.Push(ListPart(kind: ListPartKind.Element, value: try a.Dup(items[i])))
        if i < n - 2 {
            if m_sp.mid.Len() > 0 {
                try out.Push(ListPart(kind: ListPartKind.Literal, value: try a.Dup(m_sp.mid)))
            }
        } else {
            if e_sp.mid.Len() > 0 {
                try out.Push(ListPart(kind: ListPartKind.Literal, value: try a.Dup(e_sp.mid)))
            }
        }
    }
    try out.Push(ListPart(kind: ListPartKind.Element, value: try a.Dup(items[n - 1])))
    if e_sp.post.Len() > 0 {
        try out.Push(ListPart(kind: ListPartKind.Literal, value: try a.Dup(e_sp.post)))
    }
    return out.Done()[..]
}

/// Formats `items` into a single localized list string.
export ListFormat.Format(&self, a: &Arena, items: []str): OutOfMemory!str from a {
    parts := try self.FormatToParts(a, items)
    var t := Text.New(a)
    for p in parts {
        try t.Push(p.value)
    }
    return t.Done()
}
