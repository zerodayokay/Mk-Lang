// Why: ECMA-262 regular expression syntax includes ES2024 unicodeSets boolean
// class operations, multi-codepoint string sets, named captures, lookarounds, and
// post-parse backreference resolution that benefit from an explicit IR before bytecode emission.
//
// What: Range, CharPred, EvalPred, StrPred, NodeKind, AssertKind, AstNode, and Ast.
//
// How: arena-backed AST and predicate arenas storing sorted literal ranges,
// boolean CharPred trees, ES2024 StrPred trees, and named group slot lists.

/// Range is an inclusive [lo, hi] code point or UTF-16 unit interval.
export struct Range {
    export lo: u32
    export hi: u32
}

/// PredKind enumerates nodes in the boolean character-predicate tree.
export enum PredKind {
    Empty
    All
    Ranges
    Prop
    Digit
    Word
    Space
    Union
    Inter
    Diff
    Not
    Fold
}

/// CharPred represents a compiled character class or v-mode ClassSet predicate.
export struct CharPred {
    export kind: PredKind
    export a: int
    export b: int
    export flag: bool
    export prop: UnicodeProp
}

/// StrKind enumerates ES2024 ClassSet multi-codepoint / empty string set predicates.
export enum StrKind {
    Empty
    Literals
    Prop
    Union
    Inter
    Diff
}

/// StrSpan points to one UTF-16 string slice stored in Ast.str_units.
export struct StrSpan {
    export off: int
    export len: int
}

/// StrPred represents a set of multi-codepoint strings in a ClassSet expression.
export struct StrPred {
    export kind: StrKind
    export a: int
    export b: int
    export flag: bool
    export str_prop: StrPropKind
}

/// Assertion kind integer tags stored in AstNode.a / Inst.a.
export const AssertStart: int = 0
export const AssertEnd: int = 1
export const AssertWordBound: int = 2
export const AssertNotWordBound: int = 3

/// NodeKind identifies regular expression AST nodes.
export enum NodeKind {
    Empty
    Lit
    Any
    CharClass
    StringClass
    Cat
    Alt
    Quant
    Cap
    Backref
    Assert
    Look
}

/// AstNode is one node in the parsed pattern IR.
export struct AstNode {
    export kind: NodeKind
    export a: int
    export b: int
    export c: int
    export d: int
    export u: u32
    export flag: bool
    export flag2: bool
}

/// NamedGroupSlot records a capturing slot associated with a group name.
export struct NamedGroupSlot {
    export name: str
    export slots_off: int
    export slots_len: int
}

/// Ast holds all parsed nodes, predicate trees, ranges, strings, and capture metadata.
export view struct Ast {
    export arena: &Arena
    export root: int
    export flags: Flags
    export cap_count: int
    export nodes: List[AstNode]
    export kids: List[int]
    export ranges: List[Range]
    export preds: List[CharPred]
    export str_units: List[u16]
    export str_spans: List[StrSpan]
    export str_preds: List[StrPred]
    export group_names: List[str]
    export group_slots: List[int]
    export named_groups: List[NamedGroupSlot]
}

/// NewAst constructs an empty Ast backed by arena.
export NewAst(a: &Arena, flags: Flags): Ast from a {
    return Ast(
        arena: a,
        root: -1,
        flags,
        cap_count: 0,
        nodes: List[AstNode].New(a),
        kids: List[int].New(a),
        ranges: List[Range].New(a),
        preds: List[CharPred].New(a),
        str_units: List[u16].New(a),
        str_spans: List[StrSpan].New(a),
        str_preds: List[StrPred].New(a),
        group_names: List[str].New(a),
        group_slots: List[int].New(a),
        named_groups: List[NamedGroupSlot].New(a),
    )
}

/// AddNode appends an AstNode and returns its index.
export Ast.AddNode(mut self, n: AstNode): OutOfMemory!int {
    idx := self.nodes.Len()
    try self.nodes.Push(n)
    return idx
}

/// MakeNode creates a node with common fields set cleanly.
export MakeNode(kind: NodeKind): AstNode {
    return AstNode(kind, ..zero)
}

/// AddPred appends a CharPred and returns its index.
export Ast.AddPred(mut self, p: CharPred): OutOfMemory!int {
    idx := self.preds.Len()
    try self.preds.Push(p)
    return idx
}

/// MakePred builds a CharPred node with default metadata.
export MakePred(kind: PredKind, a: int, b: int, flag: bool): CharPred {
    return CharPred(
        kind,
        a,
        b,
        flag,
        prop: EmptyProp(),
    )
}

/// AddRanges appends sorted merged ranges to Ast.ranges and returns a PRanges pred index.
export Ast.AddSortedRanges(mut self, raw_rs: mut []Range): OutOfMemory!int {
    if raw_rs.Len() == 0 {
        return try self.AddPred(MakePred(PredKind.Empty, 0, 0, false))
    }
    SortRanges(raw_rs)
    off := self.ranges.Len()
    var prev := raw_rs[0]
    for i in 1..raw_rs.Len() {
        cur := raw_rs[i]
        if cur.lo <= prev.hi + 1 {
            if cur.hi > prev.hi {
                prev.hi = cur.hi
            }
        } else {
            try self.ranges.Push(prev)
            prev = cur
        }
    }
    try self.ranges.Push(prev)
    len := self.ranges.Len() - off
    return try self.AddPred(MakePred(PredKind.Ranges, off, len, false))
}

SortRanges(rs: mut []Range) {
    n := rs.Len()
    if n <= 1 {
        return
    }
    for i in 1..n {
        key := rs[i]
        var j := i - 1
        for j >= 0 && (rs[j].lo > key.lo || (rs[j].lo == key.lo && rs[j].hi > key.hi)) {
            rs[j + 1] = rs[j]
            j -= 1
        }
        rs[j + 1] = key
    }
}

/// AddStrPred appends a StrPred and returns its index.
export Ast.AddStrPred(mut self, p: StrPred): OutOfMemory!int {
    idx := self.str_preds.Len()
    try self.str_preds.Push(p)
    return idx
}

/// MakeStrPred builds a StrPred node with default metadata.
export MakeStrPred(kind: StrKind, a: int, b: int, flag: bool): StrPred {
    return StrPred(kind, a, b, flag, ..zero)
}

/// AddStrSpan appends units into Ast.str_units and records its span in Ast.str_spans.
export Ast.AddLiteralStr(mut self, s: []u16): OutOfMemory!StrSpan {
    off := self.str_units.Len()
    try self.str_units.Extend(s)
    sp := StrSpan(off, len: s.Len())
    return sp
}

/// EvalPred evaluates character predicate id against scalar or code unit cp.
export EvalPred(preds: []CharPred, ranges: []Range, id: int, cp: u32): bool {
    if id < 0 || id >= preds.Len() {
        return false
    }
    p := preds[id]
    if p.kind == PredKind.Empty {
        return false
    }
    if p.kind == PredKind.All {
        return true
    }
    if p.kind == PredKind.Ranges {
        return InRanges(ranges[p.a..p.a + p.b], cp)
    }
    if p.kind == PredKind.Prop {
        return MatchUnicodeProp(p.prop, cp)
    }
    if p.kind == PredKind.Digit {
        return cp >= 0x30 && cp <= 0x39
    }
    if p.kind == PredKind.Word {
        return IsWordChar(cp, p.flag)
    }
    if p.kind == PredKind.Space {
        return IsEcmaWhitespace(cp)
    }
    if p.kind == PredKind.Union {
        return EvalPred(preds, ranges, p.a, cp) || EvalPred(preds, ranges, p.b, cp)
    }
    if p.kind == PredKind.Inter {
        return EvalPred(preds, ranges, p.a, cp) && EvalPred(preds, ranges, p.b, cp)
    }
    if p.kind == PredKind.Diff {
        return EvalPred(preds, ranges, p.a, cp) && !EvalPred(preds, ranges, p.b, cp)
    }
    if p.kind == PredKind.Not {
        return !EvalPred(preds, ranges, p.a, cp)
    }
    // PredKind.Fold: p.flag holds unicode_mode
    return EvalFoldPred(preds, ranges, p.a, cp, p.flag)
}

EvalFoldPred(preds: []CharPred, ranges: []Range, child: int, cp: u32, unicode_mode: bool): bool {
    if EvalPred(preds, ranges, child, cp) {
        return true
    }
    if cp < 0x80 {
        if cp >= 0x61 && cp <= 0x7A {
            return EvalPred(preds, ranges, child, cp - 0x20)
        }
        if cp >= 0x41 && cp <= 0x5A {
            return EvalPred(preds, ranges, child, cp + 0x20)
        }
        return false
    }
    if unicode_mode {
        idx := FindU32(FoldKeys, cp)
        if idx < 0 {
            return false
        }
        var cur := FoldNext[idx]
        for cur != cp {
            if EvalPred(preds, ranges, child, cur) {
                return true
            }
            cur = NextUnicodeFold(cur)
        }
        return false
    }
    if cp > 0xFFFF {
        return false
    }
    idx := FindU16(LegKeys, Trunc[u16](cp))
    if idx < 0 {
        return false
    }
    c16 := Trunc[u16](cp)
    var cur := LegNext[idx]
    for cur != c16 {
        if EvalPred(preds, ranges, child, u32(cur)) {
            return true
        }
        ni := FindU16(LegKeys, cur)
        if ni < 0 {
            break
        }
        cur = LegNext[ni]
    }
    return false
}

InRanges(rs: []Range, cp: u32): bool {
    var lo := 0
    var hi := rs.Len()
    for lo < hi {
        mid := lo + (hi - lo) / 2
        r := rs[mid]
        if cp < r.lo {
            hi = mid
        } else if cp > r.hi {
            lo = mid + 1
        } else {
            return true
        }
    }
    return false
}

/// MatchStrPredAt checks whether slice candidate (UTF-16 units) belongs to string set id.
export ContainsInStrPred(
    spreds: []StrPred,
    spans: []StrSpan,
    str_units: []u16,
    id: int,
    cand: []u16,
    ignore_case: bool,
): bool {
    if id < 0 || id >= spreds.Len() {
        return false
    }
    sp := spreds[id]
    if sp.kind == StrKind.Empty {
        return false
    }
    if sp.kind == StrKind.Literals {
        for i in sp.a..sp.a + sp.b {
            s := spans[i]
            lit := str_units[s.off..s.off + s.len]
            if UnitsEqualFold(lit, cand, ignore_case, true) {
                return true
            }
        }
        return false
    }
    if sp.kind == StrKind.Prop {
        if cand.Len() == 0 {
            return false
        }
        ml := MatchStringPropAt(sp.str_prop, cand, 0)
        return ml == cand.Len()
    }
    if sp.kind == StrKind.Union {
        return ContainsInStrPred(spreds, spans, str_units, sp.a, cand, ignore_case) ||
            ContainsInStrPred(spreds, spans, str_units, sp.b, cand, ignore_case)
    }
    if sp.kind == StrKind.Inter {
        return ContainsInStrPred(spreds, spans, str_units, sp.a, cand, ignore_case) &&
            ContainsInStrPred(spreds, spans, str_units, sp.b, cand, ignore_case)
    }
    // StrKind.Diff
    return ContainsInStrPred(spreds, spans, str_units, sp.a, cand, ignore_case) &&
        !ContainsInStrPred(spreds, spans, str_units, sp.b, cand, ignore_case)
}

/// CollectStrMatchesAt finds all distinct UTF-16 match lengths at pos in units satisfying spred id,
/// appended into out_lens sorted longest-first (for greedy/spec-ordered ClassSet matching).
export CollectStrMatchesAt(
    spreds: []StrPred,
    spans: []StrSpan,
    str_units: []u16,
    id: int,
    units: []u16,
    pos: int,
    ignore_case: bool,
    rev: bool,
    out_lens: mut List[int],
): OutOfMemory!void {
    out_lens.Clear()
    if id < 0 || id >= spreds.Len() {
        return
    }
    try CollectRawStrCandidates(
        spreds,
        spans,
        str_units,
        id,
        units,
        pos,
        ignore_case,
        rev,
        out_lens,
    )
    // Filter Inter/Diff predicates and sort longest-first, deduplicating lengths.
    var w := 0
    for r in 0..out_lens.Len() {
        ml := out_lens[r]
        if ml < 0 {
            continue
        }
        cand := if rev { units[pos - ml..pos] } else { units[pos..pos + ml] }
        if !ContainsInStrPred(spreds, spans, str_units, id, cand, ignore_case) {
            continue
        }
        var dup := false
        for prev in 0..w {
            if out_lens[prev] == ml {
                dup = true
                break
            }
        }
        if !dup {
            out_lens[w] = ml
            w += 1
        }
    }
    out_lens.Truncate(w)
    // Sort descending by length (longest match tried first).
    for i in 1..out_lens.Len() {
        key := out_lens[i]
        var j := i - 1
        for j >= 0 && out_lens[j] < key {
            out_lens[j + 1] = out_lens[j]
            j -= 1
        }
        out_lens[j + 1] = key
    }
}

CollectRawStrCandidates(
    spreds: []StrPred,
    spans: []StrSpan,
    str_units: []u16,
    id: int,
    units: []u16,
    pos: int,
    ignore_case: bool,
    rev: bool,
    out_lens: mut List[int],
): OutOfMemory!void {
    if id < 0 || id >= spreds.Len() {
        return
    }
    sp := spreds[id]
    if sp.kind == StrKind.Empty {
        return
    }
    if sp.kind == StrKind.Literals {
        for i in sp.a..sp.a + sp.b {
            s := spans[i]
            lit := str_units[s.off..s.off + s.len]
            if rev {
                if pos >= lit.Len() && UnitsEqualFold(
                    lit,
                    units[pos - lit.Len()..pos],
                    ignore_case,
                    true,
                ) {
                    try out_lens.Push(lit.Len())
                }
            } else {
                if pos + lit.Len() <= units.Len() && UnitsEqualFold(
                    lit,
                    units[pos..pos + lit.Len()],
                    ignore_case,
                    true,
                ) {
                    try out_lens.Push(lit.Len())
                }
            }
        }
        return
    }
    if sp.kind == StrKind.Prop {
        if rev {
            ml := MatchStringPropRev(sp.str_prop, units, pos)
            if ml > 0 {
                try out_lens.Push(ml)
            }
            // Also expose shorter RGI prefixes ending at pos if needed (e.g. ZWJ -> Base).
            if pos >= 2 {
                ml2 := MatchStringPropRev(StrPropKind.BasicEmoji, units, pos)
                if ml2 > 0 && ml2 != ml {
                    try out_lens.Push(ml2)
                }
            }
        } else {
            ml := MatchStringPropAt(sp.str_prop, units, pos)
            if ml > 0 {
                try out_lens.Push(ml)
            }
            if sp.str_prop == StrPropKind.RgiEmoji || sp.str_prop == StrPropKind.EmojiZwj {
                ml2 := MatchStringPropAt(StrPropKind.BasicEmoji, units, pos)
                if ml2 > 0 && ml2 != ml {
                    try out_lens.Push(ml2)
                }
            }
        }
        return
    }
    if sp.kind == StrKind.Union || sp.kind == StrKind.Inter {
        try CollectRawStrCandidates(
            spreds,
            spans,
            str_units,
            sp.a,
            units,
            pos,
            ignore_case,
            rev,
            out_lens,
        )
        try CollectRawStrCandidates(
            spreds,
            spans,
            str_units,
            sp.b,
            units,
            pos,
            ignore_case,
            rev,
            out_lens,
        )
        return
    }
    // StrKind.Diff: candidates come solely from left branch sp.a
    try CollectRawStrCandidates(
        spreds,
        spans,
        str_units,
        sp.a,
        units,
        pos,
        ignore_case,
        rev,
        out_lens,
    )
}

/// UnitsEqualFold compares two UTF-16 slices according to ignore_case and unicode_mode.
export UnitsEqualFold(a: []u16, b: []u16, ignore_case: bool, unicode_mode: bool): bool {
    if !ignore_case {
        if a.Len() != b.Len() {
            return false
        }
        for i in 0..a.Len() {
            if a[i] != b[i] {
                return false
            }
        }
        return true
    }
    if !unicode_mode {
        if a.Len() != b.Len() {
            return false
        }
        for i in 0..a.Len() {
            ca := Canonicalize(u32(a[i]), true, false)
            cb := Canonicalize(u32(b[i]), true, false)
            if ca != cb {
                return false
            }
        }
        return true
    }
    var ia := 0
    var ib := 0
    for ia < a.Len() && ib < b.Len() {
        ra := ReadScalarFwd(a, ia, true)
        rb := ReadScalarFwd(b, ib, true)
        if Canonicalize(ra.cp, true, true) != Canonicalize(rb.cp, true, true) {
            return false
        }
        ia = ra.next
        ib = rb.next
    }
    return ia == a.Len() && ib == b.Len()
}
