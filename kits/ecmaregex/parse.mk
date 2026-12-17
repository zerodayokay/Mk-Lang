// Why: parses full ECMA-262 regular expression syntax over UTF-16 code units,
// validating ES2024 unicodeSets/unicode rules, ES2025 inline modifiers and branched
// named captures, and Annex B non-unicode fallbacks.
//
// What: ParsePattern and internal Parser state machine with post-parse backreference
// and capture-name resolution.
//
// How: recursive descent (bounded by MaxPatternDepth) writing into a caller-owned Ast
// kept distinct from Parser's borrowed input slice, followed by a linear resolve pass.
// Without u or v, a pattern whose \k turns out to share it with a named group is
// parsed a second time, reading \k as a named backreference.

import std.math
import std.text

struct BranchMark {
    alt_id: int
    branch_idx: int
}

struct NamedDef {
    name: str
    slot: int
    path_off: int
    path_len: int
}

struct PendingBackref {
    node_idx: int
    at: int
    raw_digits: int
    digit_len: int
    is_named: bool
    name: str
    cur_i: bool
}

view struct Parser {
    units: []u16
    flags: Flags
    pos: int
    depth: int
    next_alt_id: int
    branch_stack: List[BranchMark]
    named_defs: List[NamedDef]
    def_paths: List[BranchMark]
    pending_refs: List[PendingBackref]
    // named_k reads \k as a named backreference; when false, \k is a plain
    // k, outside a class and in one.
    named_k: bool
    // saw_k is set by every \k the parse met.
    saw_k: bool
}

/// ParsePattern parses UTF-16 code units pattern using flags into an Ast.
export ParsePattern(a: &Arena, units: []u16, flags: Flags): Error!Ast from a {
    // Without u or v, \k is a plain k unless the pattern names a capture
    // group (ECMA-262 Annex B), which only the whole pattern tells: the
    // first parse reads it so, and a pattern holding both is parsed again
    // reading \k as a named backreference, as u and v always do.
    named_k := flags.IsUnicode()
    var saw_k := false
    ast := try ParseWith(a, units, flags, named_k, mut saw_k)
    if !named_k && saw_k && ast.named_groups.Len() > 0 {
        return try ParseWith(a, units, flags, true, mut saw_k)
    }
    return ast
}

// ParseWith parses units once, reading \k as a named backreference when
// named_k holds, and sets saw_k when the pattern holds a \k.
ParseWith(a: &Arena, units: []u16, flags: Flags, named_k: bool, saw_k: mut bool): Error!Ast from a {
    var ast := NewAst(a, flags)
    var p := Parser(
        units,
        flags,
        next_alt_id: 1,
        branch_stack: List[BranchMark].New(a),
        named_defs: List[NamedDef].New(a),
        def_paths: List[BranchMark].New(a),
        pending_refs: List[PendingBackref].New(a),
        named_k,
        ..zero
    )
    root := try p.ParseDisjunction(
        mut ast,
        false,
        flags.ignore_case,
        flags.multiline,
        flags.dot_all,
    )
    if p.pos < p.units.Len() {
        fail InvalidPattern(reason: "unexpected ')' in pattern", at: p.pos)
    }
    ast.root = root
    try p.FinalizeNamedGroups(mut ast)
    try ResolveBackrefs(mut ast, p.units, p.pending_refs.Items(), p.flags)
    *saw_k = p.saw_k
    return ast
}

Parser.ParseDisjunction(
    mut self,
    ast: mut Ast,
    stop_paren: bool,
    cur_i: bool,
    cur_m: bool,
    cur_s: bool,
): Error!int {
    a := ast.arena
    alt_id := self.next_alt_id
    self.next_alt_id += 1
    var branch_idx := 0
    try self.branch_stack.Push(BranchMark(alt_id, branch_idx: 0))

    var branches := List[int].New(a)
    for {
        b := try self.ParseAlternative(ast, stop_paren, cur_i, cur_m, cur_s)
        try branches.Push(b)
        if self.pos < self.units.Len() && self.units[self.pos] == u16(b'|') {
            self.pos += 1
            branch_idx += 1
            top := self.branch_stack.Len() - 1
            self.branch_stack[top] = BranchMark(alt_id, branch_idx)
            continue
        }
        break
    }
    _ = self.branch_stack.Pop()

    if branches.Len() == 1 {
        return branches[0]
    }
    off := ast.kids.Len()
    try ast.kids.Extend(branches.Items())
    var nd := MakeNode(NodeKind.Alt)
    nd.a = off
    nd.b = branches.Len()
    return try ast.AddNode(nd)
}

Parser.ParseAlternative(
    mut self,
    ast: mut Ast,
    stop_paren: bool,
    cur_i: bool,
    cur_m: bool,
    cur_s: bool,
): Error!int {
    a := ast.arena
    var terms := List[int].New(a)
    for self.pos < self.units.Len() {
        u := self.units[self.pos]
        if u == u16(b'|') {
            break
        }
        if stop_paren && u == u16(b')') {
            break
        }
        if !stop_paren && u == u16(b')') {
            if self.flags.IsUnicode() {
                fail InvalidPattern(reason: "unmatched ')' in pattern", at: self.pos)
            }
            break
        }
        if u == u16(b'*') || u == u16(b'+') || u == u16(b'?') {
            fail InvalidPattern(reason: "nothing to repeat", at: self.pos)
        }
        if u == u16(b'{') {
            qprobe := self.ProbeQuantifier(self.pos)
            if qprobe.ok {
                fail InvalidPattern(reason: "nothing to repeat", at: self.pos)
            }
            if self.flags.IsUnicode() {
                fail InvalidPattern(
                    reason: "lonely quantifier bracket '{' in u/v mode",
                    at: self.pos,
                )
            }
        }
        if self.flags.IsUnicode() && (u == u16(b'}') || u == u16(b']')) {
            fail InvalidPattern(reason: "unescaped syntax bracket in u/v mode", at: self.pos)
        }
        term := try self.ParseTerm(ast, cur_i, cur_m, cur_s)
        try terms.Push(term)
    }
    if terms.Len() == 0 {
        return try ast.AddNode(MakeNode(NodeKind.Empty))
    }
    if terms.Len() == 1 {
        return terms[0]
    }
    off := ast.kids.Len()
    try ast.kids.Extend(terms.Items())
    var nd := MakeNode(NodeKind.Cat)
    nd.a = off
    nd.b = terms.Len()
    return try ast.AddNode(nd)
}

Parser.ParseTerm(mut self, ast: mut Ast, cur_i: bool, cur_m: bool, cur_s: bool): Error!int {
    cap_before := ast.cap_count
    atom := try self.ParseAtom(ast, cur_i, cur_m, cur_s)
    cap_after := ast.cap_count

    if self.pos >= self.units.Len() {
        return atom
    }
    qpos := self.pos
    u := self.units[self.pos]
    var has_q := false
    var min_rep := 0
    var max_rep := -1
    if u == u16(b'*') {
        has_q = true
        min_rep = 0
        max_rep = -1
        self.pos += 1
    } else if u == u16(b'+') {
        has_q = true
        min_rep = 1
        max_rep = -1
        self.pos += 1
    } else if u == u16(b'?') {
        has_q = true
        min_rep = 0
        max_rep = 1
        self.pos += 1
    } else if u == u16(b'{') {
        qp := self.ProbeQuantifier(self.pos)
        if qp.ok {
            has_q = true
            min_rep = qp.min
            max_rep = qp.max
            self.pos = qp.end
            if max_rep >= 0 && min_rep > max_rep {
                fail InvalidPattern(reason: "numbers out of order in {} quantifier", at: qpos)
            }
        } else if self.flags.IsUnicode() {
            fail InvalidPattern(reason: "incomplete quantifier in u/v mode", at: qpos)
        }
    }
    if !has_q {
        return atom
    }

    nd := ast.nodes[atom]
    if nd.kind == NodeKind.Assert {
        fail InvalidPattern(reason: "cannot quantify assertion", at: qpos)
    }
    if nd.kind == NodeKind.Look {
        if self.flags.IsUnicode() || nd.flag2 {
            fail InvalidPattern(
                reason: "cannot quantify lookaround in u/v mode or lookbehind",
                at: qpos,
            )
        }
    }
    var greedy := true
    if self.pos < self.units.Len() && self.units[self.pos] == u16(b'?') {
        greedy = false
        self.pos += 1
    }
    var qnode := MakeNode(NodeKind.Quant)
    qnode.a = atom
    qnode.b = min_rep
    qnode.c = max_rep
    qnode.flag = greedy
    if cap_after > cap_before {
        qnode.d = cap_before + 1
        qnode.u = Trunc[u32](cap_after - cap_before)
    }
    return try ast.AddNode(qnode)
}

Parser.ProbeQuantifier(&self, i: int): (ok: bool, min: int, max: int, end: int) {
    no := (ok: false, min: 0, max: 0, end: i)
    var j := i + 1
    r1 := ReadDecInt(self.units, j)
    if r1.end == j {
        return no
    }
    j = r1.end
    if j >= self.units.Len() {
        return no
    }
    var max_v := r1.val
    if self.units[j] == u16(b',') {
        j += 1
        if j >= self.units.Len() {
            return no
        }
        if self.units[j] == u16(b'}') {
            max_v = -1
        } else {
            r2 := ReadDecInt(self.units, j)
            if r2.end == j {
                return no
            }
            max_v = r2.val
            j = r2.end
        }
    }
    if j >= self.units.Len() || self.units[j] != u16(b'}') {
        return no
    }
    return (ok: true, min: r1.val, max: max_v, end: j + 1)
}

ReadDecInt(units: []u16, start: int): (val: int, end: int) {
    var j := start
    var v := 0
    for j < units.Len() && units[j] >= u16(b'0') && units[j] <= u16(b'9') {
        if v < 1_000_000_000 {
            v = v * 10 + Cast[int](units[j] - u16(b'0'))
        }
        j += 1
    }
    return (val: v, end: j)
}

Parser.ParseAtom(mut self, ast: mut Ast, cur_i: bool, cur_m: bool, cur_s: bool): Error!int {
    u := self.units[self.pos]
    if u == u16(b'^') {
        self.pos += 1
        var nd := MakeNode(NodeKind.Assert)
        nd.a = AssertStart
        nd.flag = cur_m
        return try ast.AddNode(nd)
    }
    if u == u16(b'$') {
        self.pos += 1
        var nd := MakeNode(NodeKind.Assert)
        nd.a = AssertEnd
        nd.flag = cur_m
        return try ast.AddNode(nd)
    }
    if u == u16(b'.') {
        self.pos += 1
        var nd := MakeNode(NodeKind.Any)
        nd.flag = cur_s
        return try ast.AddNode(nd)
    }
    if u == u16(b'[') {
        self.pos += 1
        return try self.ParseCharClass(ast, cur_i)
    }
    if u == u16(b'(') {
        return try self.ParseGroup(ast, cur_i, cur_m, cur_s)
    }
    if u == u16(b'\\') {
        return try self.ParseAtomEscape(ast, cur_i)
    }
    r := ReadScalarFwd(self.units, self.pos, self.flags.IsUnicode())
    self.pos = r.next
    return try MakeLitNode(ast, r.cp, cur_i, self.flags.IsUnicode())
}

MakeLitNode(ast: mut Ast, cp: u32, cur_i: bool, unicode_mode: bool): OutOfMemory!int {
    return try ast.AddNode(MakeLitCopy(cp, cur_i, unicode_mode))
}

Parser.ParseGroup(mut self, ast: mut Ast, cur_i: bool, cur_m: bool, cur_s: bool): Error!int {
    gpos := self.pos
    if self.depth >= MaxPatternDepth {
        fail InvalidPattern(reason: "group nesting too deep", at: gpos)
    }
    self.depth += 1
    res := try self.ParseGroupBody(ast, gpos, cur_i, cur_m, cur_s)
    self.depth -= 1
    return res
}

Parser.ParseGroupBody(
    mut self,
    ast: mut Ast,
    gpos: int,
    cur_i: bool,
    cur_m: bool,
    cur_s: bool,
): Error!int {
    self.pos += 1 // skip '('
    if self.pos >= self.units.Len() {
        fail InvalidPattern(reason: "unterminated group", at: gpos)
    }
    if self.units[self.pos] == u16(b'?') {
        self.pos += 1
        if self.pos >= self.units.Len() {
            fail InvalidPattern(reason: "unterminated group header", at: gpos)
        }
        q := self.units[self.pos]
        if q == u16(b':') {
            self.pos += 1
            body := try self.ParseDisjunction(ast, true, cur_i, cur_m, cur_s)
            try self.ExpectCloseParen(gpos)
            return body
        }
        if q == u16(b'=') || q == u16(b'!') {
            self.pos += 1
            return try self.ParseLook(ast, gpos, q == u16(b'='), false, cur_i, cur_m, cur_s)
        }
        if q == u16(b'<') {
            self.pos += 1
            if self.pos < self.units.Len() && (self.units[self.pos] == u16(b'=') || self.units[self.pos] == u16(b'!')) {
                pos_flag := self.units[self.pos] == u16(b'=')
                self.pos += 1
                return try self.ParseLook(ast, gpos, pos_flag, true, cur_i, cur_m, cur_s)
            }
            name := try self.ParseGroupName(ast.arena, gpos)
            slot := try self.AllocNamedCap(ast, name, gpos)
            body := try self.ParseDisjunction(ast, true, cur_i, cur_m, cur_s)
            try self.ExpectCloseParen(gpos)
            var cap := MakeNode(NodeKind.Cap)
            cap.a = body
            cap.b = slot
            return try ast.AddNode(cap)
        }
        if q == u16(b'i') || q == u16(b'm') || q == u16(b's') || q == u16(b'-') {
            return try self.ParseModifierGroup(ast, gpos, cur_i, cur_m, cur_s)
        }
        fail InvalidPattern(reason: "invalid group prefix", at: gpos)
    }
    ast.cap_count += 1
    slot := ast.cap_count
    body := try self.ParseDisjunction(ast, true, cur_i, cur_m, cur_s)
    try self.ExpectCloseParen(gpos)
    var cap := MakeNode(NodeKind.Cap)
    cap.a = body
    cap.b = slot
    return try ast.AddNode(cap)
}

Parser.ParseLook(
    mut self,
    ast: mut Ast,
    gpos: int,
    positive: bool,
    lookbehind: bool,
    cur_i: bool,
    cur_m: bool,
    cur_s: bool,
): Error!int {
    cap_before := ast.cap_count
    body := try self.ParseDisjunction(ast, true, cur_i, cur_m, cur_s)
    try self.ExpectCloseParen(gpos)
    cap_after := ast.cap_count
    var lk := MakeNode(NodeKind.Look)
    lk.a = body
    lk.flag = positive
    lk.flag2 = lookbehind
    if cap_after > cap_before {
        lk.b = cap_before + 1
        lk.c = cap_after - cap_before
    }
    return try ast.AddNode(lk)
}

Parser.ParseModifierGroup(
    mut self,
    ast: mut Ast,
    gpos: int,
    cur_i: bool,
    cur_m: bool,
    cur_s: bool,
): Error!int {
    var ni := cur_i
    var nm := cur_m
    var ns := cur_s
    var seen_mask: u32 = 0
    var neg := false
    var any := false
    for self.pos < self.units.Len() && self.units[self.pos] != u16(b':') {
        u := self.units[self.pos]
        self.pos += 1
        if u == u16(b'-') {
            if neg {
                fail InvalidPattern(reason: "repeated '-' in inline modifier group", at: gpos)
            }
            neg = true
            continue
        }
        var bit: u32 = 0
        if u == u16(b'i') {
            bit = 1
            ni = !neg
        } else if u == u16(b'm') {
            bit = 2
            nm = !neg
        } else if u == u16(b's') {
            bit = 4
            ns = !neg
        } else {
            fail InvalidPattern(reason: "invalid inline modifier flag", at: gpos)
        }
        if (seen_mask & bit) != 0 {
            fail InvalidPattern(reason: "duplicate flag in inline modifier group", at: gpos)
        }
        seen_mask |= bit
        any = true
    }
    if !any || self.pos >= self.units.Len() || self.units[self.pos] != u16(b':') {
        fail InvalidPattern(reason: "invalid inline modifier group", at: gpos)
    }
    self.pos += 1
    body := try self.ParseDisjunction(ast, true, ni, nm, ns)
    try self.ExpectCloseParen(gpos)
    return body
}

Parser.ExpectCloseParen(mut self, gpos: int): Error!void {
    if self.pos >= self.units.Len() || self.units[self.pos] != u16(b')') {
        fail InvalidPattern(reason: "unterminated group (expected ')')", at: gpos)
    }
    self.pos += 1
}

Parser.ParseGroupName(mut self, a: &Arena, gpos: int): Error!str {
    var name_units := List[u16].New(a)
    for self.pos < self.units.Len() && self.units[self.pos] != u16(b'>') {
        u := self.units[self.pos]
        if u == u16(b'\\') {
            self.pos += 1
            if self.pos >= self.units.Len() || self.units[self.pos] != u16(b'u') {
                fail InvalidPattern(reason: "invalid escape in group name", at: gpos)
            }
            self.pos += 1
            cp := try self.ReadUnicodeEscape(gpos)
            try AppendScalarUtf16(mut name_units, cp)
            continue
        }
        r := ReadScalarFwd(self.units, self.pos, true)
        self.pos = r.next
        try AppendScalarUtf16(mut name_units, r.cp)
    }
    if self.pos >= self.units.Len() || self.units[self.pos] != u16(b'>') || name_units.Len() == 0 {
        fail InvalidPattern(reason: "invalid or empty capture group name", at: gpos)
    }
    self.pos += 1
    sl := name_units.Items()
    r0 := ReadScalarFwd(sl, 0, true)
    if !IsIdentStart(r0.cp) {
        fail InvalidPattern(reason: "invalid start character in capture group name", at: gpos)
    }
    var k := r0.next
    for k < sl.Len() {
        rk := ReadScalarFwd(sl, k, true)
        if !IsIdentPart(rk.cp) {
            fail InvalidPattern(reason: "invalid character in capture group name", at: gpos)
        }
        k = rk.next
    }
    return try UnitsToUtf8(a, sl)
}

IsIdentStart(cp: u32): bool {
    if (cp >= 0x41 && cp <= 0x5A) || (cp >= 0x61 && cp <= 0x7A) || cp == 0x5F || cp == 0x24 {
        return true
    }
    if cp < 0x80 || (cp >= 0xD800 && cp <= 0xDFFF) || cp > 0x10FFFF {
        return false
    }
    return text.Has(Cast[char](cp), text.Property.IdStart)
}

IsIdentPart(cp: u32): bool {
    if IsIdentStart(cp) || (cp >= 0x30 && cp <= 0x39) || cp == 0x200C || cp == 0x200D {
        return true
    }
    if cp < 0x80 || (cp >= 0xD800 && cp <= 0xDFFF) || cp > 0x10FFFF {
        return false
    }
    return text.Has(Cast[char](cp), text.Property.IdContinue)
}

UnitsToUtf8(a: &Arena, units: []u16): OutOfMemory!str from a {
    var t := Text.New(a)
    var i := 0
    for i < units.Len() {
        r := ReadScalarFwd(units, i, true)
        c := if r.cp >= 0xD800 && r.cp <= 0xDFFF { Cast[char](0xFFFD) } else { Cast[char](r.cp) }
        try t.PushChar(c)
        i = r.next
    }
    return t.Done()
}

Parser.AllocNamedCap(mut self, ast: mut Ast, name: str into self, gpos: int): Error!int {
    cur_off := self.def_paths.Len()
    cur_len := self.branch_stack.Len()
    for i in 0..self.named_defs.Len() {
        prev := self.named_defs[i]
        if prev.name == name {
            if !self.HasDistinctAlt(prev.path_off, prev.path_len, self.branch_stack.Items()) {
                fail InvalidPattern(
                    reason: "duplicate capture group name in same alternative",
                    at: gpos,
                )
            }
        }
    }
    try self.def_paths.Extend(self.branch_stack.Items())
    ast.cap_count += 1
    slot := ast.cap_count
    try self.named_defs.Push(NamedDef(name, slot, path_off: cur_off, path_len: cur_len))
    return slot
}

Parser.HasDistinctAlt(&self, off: int, plen: int, cur: []BranchMark): bool {
    lim := math.Min(plen, cur.Len())
    for i in 0..lim {
        pm := self.def_paths[off + i]
        cm := cur[i]
        if pm.alt_id == cm.alt_id && pm.branch_idx != cm.branch_idx {
            return true
        }
    }
    return false
}

Parser.ParseAtomEscape(mut self, ast: mut Ast, cur_i: bool): Error!int {
    esc_pos := self.pos
    if self.pos + 1 >= self.units.Len() {
        fail InvalidPattern(reason: "trailing backslash in pattern", at: esc_pos)
    }
    self.pos += 1
    e := self.units[self.pos]
    self.pos += 1
    u_mode := self.flags.IsUnicode()
    if e == u16(b'b') || e == u16(b'B') {
        var nd := MakeNode(NodeKind.Assert)
        nd.a = if e == u16(b'b') { AssertWordBound } else { AssertNotWordBound }
        nd.flag2 = cur_i && u_mode
        return try ast.AddNode(nd)
    }
    if e == u16(b'd') || e == u16(b'D') || e == u16(b'w') || e == u16(b'W') || e == u16(b's') || e == u16(b'S') {
        pred := try BuildBuiltinClassPred(ast, e, cur_i, u_mode)
        var nd := MakeNode(NodeKind.CharClass)
        nd.a = pred
        return try ast.AddNode(nd)
    }
    if (e == u16(b'p') || e == u16(b'P')) && u_mode {
        self.pos -= 2
        ca := try self.ParsePropEscapeAtom(ast, e == u16(b'P'), self.flags.unicode_sets, cur_i)
        if ca.has_strings {
            var nd := MakeNode(NodeKind.StringClass)
            nd.a = ca.pred_id
            nd.b = ca.str_id
            nd.flag = true
            nd.flag2 = cur_i
            return try ast.AddNode(nd)
        }
        var pred := ca.pred_id
        if cur_i && !self.flags.unicode_sets {
            pred = try ast.AddPred(MakePred(PredKind.Fold, pred, 0, true))
        }
        var nd := MakeNode(NodeKind.CharClass)
        nd.a = pred
        return try ast.AddNode(nd)
    }
    if e == u16(b'k') {
        self.saw_k = true
        if !self.named_k {
            return try ast.AddNode(MakeLitCopy(u32(b'k'), cur_i, false))
        }
        if self.pos < self.units.Len() && self.units[self.pos] == u16(b'<') {
            self.pos += 1
            name := try self.ParseGroupName(ast.arena, esc_pos)
            var nd := MakeNode(NodeKind.Backref)
            nd.flag = cur_i
            nd.flag2 = u_mode
            idx := try ast.AddNode(nd)
            try self.pending_refs.Push(PendingBackref(
                node_idx: idx,
                at: esc_pos,
                raw_digits: 0,
                digit_len: 0,
                is_named: true,
                name,
                cur_i,
            ))
            return idx
        }
        if u_mode {
            fail InvalidPattern(reason: "invalid \\k escape in u/v mode", at: esc_pos)
        }
        fail InvalidPattern(reason: "invalid \\k escape without group name", at: esc_pos)
    }
    if e >= u16(b'1') && e <= u16(b'9') {
        var val := Cast[int](e - u16(b'0'))
        var dlen := 1
        for self.pos < self.units.Len() && self.units[self.pos] >= u16(b'0') && self.units[self.pos] <= u16(b'9') {
            if val < 10_000_000 {
                val = val * 10 + Cast[int](self.units[self.pos] - u16(b'0'))
            }
            dlen += 1
            self.pos += 1
        }
        var nd := MakeNode(NodeKind.Backref)
        nd.flag = cur_i
        nd.flag2 = u_mode
        idx := try ast.AddNode(nd)
        try self.pending_refs.Push(PendingBackref(
            node_idx: idx,
            at: esc_pos,
            raw_digits: val,
            digit_len: dlen,
            is_named: false,
            name: "",
            cur_i,
        ))
        return idx
    }
    if e == u16(b'0') {
        if self.pos < self.units.Len() && self.units[self.pos] >= u16(b'0') && self.units[self.pos] <= u16(b'9') {
            if u_mode {
                fail InvalidPattern(
                    reason: "invalid decimal escape after \\0 in u/v mode",
                    at: esc_pos,
                )
            }
            var val: u32 = 0
            for _ in 0..2 {
                if self.pos < self.units.Len() && self.units[self.pos] >= u16(b'0') && self.units[self.pos] <= u16(b'7') {
                    val = val * 8 + u32(self.units[self.pos] - u16(b'0'))
                    self.pos += 1
                } else {
                    break
                }
            }
            return try MakeLitNode(ast, val, cur_i, u_mode)
        }
        return try MakeLitNode(ast, 0, cur_i, u_mode)
    }
    if e == u16(b'f') {
        return try MakeLitNode(ast, 0x0C, cur_i, u_mode)
    }
    if e == u16(b'n') {
        return try MakeLitNode(ast, 0x0A, cur_i, u_mode)
    }
    if e == u16(b'r') {
        return try MakeLitNode(ast, 0x0D, cur_i, u_mode)
    }
    if e == u16(b't') {
        return try MakeLitNode(ast, 0x09, cur_i, u_mode)
    }
    if e == u16(b'v') {
        return try MakeLitNode(ast, 0x0B, cur_i, u_mode)
    }
    if e == u16(b'c') {
        if self.pos < self.units.Len() {
            cc := self.units[self.pos]
            if (cc >= u16(b'a') && cc <= u16(b'z')) || (cc >= u16(b'A') && cc <= u16(b'Z')) {
                self.pos += 1
                return try MakeLitNode(ast, u32(cc) % 32, cur_i, u_mode)
            }
        }
        if u_mode {
            fail InvalidPattern(reason: "invalid \\c control escape", at: esc_pos)
        }
        l1 := try MakeLitNode(ast, u32(b'\\'), cur_i, u_mode)
        l2 := try MakeLitNode(ast, u32(b'c'), cur_i, u_mode)
        var arr: [2]int = [l1, l2]
        off := ast.kids.Len()
        try ast.kids.Extend(&arr)
        var cat := MakeNode(NodeKind.Cat)
        cat.a = off
        cat.b = 2
        return try ast.AddNode(cat)
    }
    if e == u16(b'x') {
        if hx := self.TryHexFixed(2) {
            return try MakeLitNode(ast, hx, cur_i, u_mode)
        }
        if u_mode {
            fail InvalidPattern(reason: "invalid \\x hex escape", at: esc_pos)
        }
        return try MakeLitNode(ast, u32(b'x'), cur_i, u_mode)
    }
    if e == u16(b'u') {
        cp := try self.ReadUnicodeEscape(esc_pos)
        return try MakeLitNode(ast, cp, cur_i, u_mode)
    }
    if u_mode {
        if IsSyntaxEscape(e) || e == u16(b'/') {
            return try MakeLitNode(ast, u32(e), cur_i, u_mode)
        }
        fail InvalidPattern(reason: "invalid identity escape in u/v mode", at: esc_pos)
    }
    return try MakeLitNode(ast, u32(e), cur_i, u_mode)
}

Parser.FinalizeNamedGroups(&self, ast: mut Ast): OutOfMemory!void {
    for i in 0..self.named_defs.Len() {
        d := self.named_defs[i]
        var found := false
        for g in 0..ast.named_groups.Len() {
            if ast.named_groups[g].name == d.name {
                found = true
                break
            }
        }
        if found {
            continue
        }
        off := ast.group_slots.Len()
        for j in i..self.named_defs.Len() {
            if self.named_defs[j].name == d.name {
                try ast.group_slots.Push(self.named_defs[j].slot)
            }
        }
        len := ast.group_slots.Len() - off
        dup_name := try ast.arena.Dup(d.name)
        try ast.named_groups.Push(NamedGroupSlot(name: dup_name, slots_off: off, slots_len: len))
        try ast.group_names.Push(dup_name)
    }
}

ResolveBackrefs(ast: mut Ast, units: []u16, refs: []PendingBackref, flags: Flags): Error!void {
    u_mode := flags.IsUnicode()
    for pr in refs {
        if pr.is_named {
            var gidx := -1
            for g in 0..ast.named_groups.Len() {
                if ast.named_groups[g].name == pr.name {
                    gidx = g
                    break
                }
            }
            if gidx < 0 {
                fail InvalidPattern(
                    reason: "backreference to unknown capture group name",
                    at: pr.at,
                )
            }
            ng := ast.named_groups[gidx]
            var bn := MakeNode(NodeKind.Backref)
            bn.a = ng.slots_off
            bn.b = ng.slots_len
            bn.flag = pr.cur_i
            bn.flag2 = u_mode
            ast.nodes[pr.node_idx] = bn
            continue
        }
        if pr.raw_digits <= ast.cap_count {
            off := ast.group_slots.Len()
            try ast.group_slots.Push(pr.raw_digits)
            var bn := MakeNode(NodeKind.Backref)
            bn.a = off
            bn.b = 1
            bn.flag = pr.cur_i
            bn.flag2 = u_mode
            ast.nodes[pr.node_idx] = bn
            continue
        }
        if u_mode {
            fail InvalidPattern(reason: "backreference index exceeds capture count", at: pr.at)
        }
        try RewriteLegacyDecimalEscape(ast, units, pr)
    }
}

RewriteLegacyDecimalEscape(ast: mut Ast, units: []u16, pr: PendingBackref): OutOfMemory!void {
    a := ast.arena
    var parts := List[int].New(a)
    start := pr.at + 1
    end := start + pr.digit_len
    d0 := units[start]
    if d0 <= u16(b'7') {
        var val := u32(d0 - u16(b'0'))
        var j := start + 1
        for j < end && units[j] >= u16(b'0') && units[j] <= u16(b'7') {
            next_v := val * 8 + u32(units[j] - u16(b'0'))
            if next_v > 255 {
                break
            }
            val = next_v
            j += 1
        }
        try parts.Push(try MakeLitNode(ast, val, pr.cur_i, false))
        for j < end {
            try parts.Push(try MakeLitNode(ast, u32(units[j]), pr.cur_i, false))
            j += 1
        }
    } else {
        for j in start..end {
            try parts.Push(try MakeLitNode(ast, u32(units[j]), pr.cur_i, false))
        }
    }
    if parts.Len() == 1 {
        ast.nodes[pr.node_idx] = ast.nodes[parts[0]]
        return
    }
    off := ast.kids.Len()
    try ast.kids.Extend(parts.Items())
    var cat := MakeNode(NodeKind.Cat)
    cat.a = off
    cat.b = parts.Len()
    ast.nodes[pr.node_idx] = cat
}

MakeLitCopy(cp: u32, cur_i: bool, unicode_mode: bool): AstNode {
    var nd := MakeNode(NodeKind.Lit)
    nd.u = cp
    nd.flag = cur_i
    nd.flag2 = unicode_mode
    return nd
}
