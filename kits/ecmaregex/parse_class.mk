// Why: character class parsing in ECMA-262 spans both u/legacy ranges and
// ES2024 v-mode boolean ClassSet expressions (\q{...}, &&, --, nested classes,
// and Unicode string properties), cleanly separated from main pattern parsing.
//
// What: Parser character-class helpers, ClassSet parsing, escape/codepoint readers,
// and UTF-16 surrogate pair coalescing in u/v mode.
//
// How: recursive descent over ClassSet expressions producing CharPred and StrPred
// tree indices inside Ast alongside MayContainStrings static validation.

import std.text

// ClassAtom represents one character/range operand or class-escape predicate inside [...].
struct ClassAtom {
    is_char: bool
    cp: u32
    pred_id: int
    str_id: int
    has_strings: bool
    may_contain_strings: bool
}

// ParseCharClass parses [...] or [^...] starting right after '[' at self.pos.
Parser.ParseCharClass(mut self, ast: mut Ast, cur_i: bool): Error!int {
    start_pos := self.pos - 1
    var negated := false
    if self.pos < self.units.Len() && self.units[self.pos] == u16(b'^') {
        negated = true
        self.pos += 1
    }
    if self.flags.unicode_sets {
        cs := try self.ParseVClassBody(ast, negated, cur_i, start_pos)
        var nd := MakeNode(NodeKind.StringClass)
        nd.a = cs.pred_id
        nd.b = cs.str_id
        nd.flag = cs.has_strings
        nd.flag2 = cur_i
        return try ast.AddNode(nd)
    }
    pred_id := try self.ParseLegacyOrUClassBody(ast, negated, cur_i, start_pos)
    var nd := MakeNode(NodeKind.CharClass)
    nd.a = pred_id
    return try ast.AddNode(nd)
}

Parser.ParseLegacyOrUClassBody(
    mut self,
    ast: mut Ast,
    negated: bool,
    cur_i: bool,
    start_pos: int,
): Error!int {
    a := ast.arena
    var ranges := List[Range].New(a)
    var preds := List[int].New(a)
    var has_pending := false
    var pend_is_char := false
    var pend_cp: u32 = 0
    var pend_pred: int = -1

    for {
        if self.pos >= self.units.Len() {
            fail InvalidPattern(reason: "unterminated character class", at: start_pos)
        }
        ch := self.units[self.pos]
        if ch == u16(b']') {
            self.pos += 1
            break
        }
        // Check range separator '-' when there is a valid pending left endpoint
        // and the next character is not ']'.
        if ch == u16(b'-') && has_pending && self.pos + 1 < self.units.Len() && self.units[self.pos + 1] != u16(b']') {
            dash_pos := self.pos
            self.pos += 1
            right := try self.ReadClassItem(ast, false, cur_i)
            if pend_is_char && right.is_char {
                if right.cp < pend_cp {
                    fail InvalidPattern(
                        reason: "range out of order in character class",
                        at: dash_pos,
                    )
                }
                try ranges.Push(Range(lo: pend_cp, hi: right.cp))
                has_pending = false
                continue
            }
            if self.flags.IsUnicode() {
                fail InvalidPattern(reason: "invalid character class range", at: dash_pos)
            }
            try FlushClassAtom(mut ranges, mut preds, pend_is_char, pend_cp, pend_pred)
            try ranges.Push(Range(lo: u32(b'-'), hi: u32(b'-')))
            try FlushClassAtom(mut ranges, mut preds, right.is_char, right.cp, right.pred_id)
            has_pending = false
            continue
        }
        if has_pending {
            try FlushClassAtom(mut ranges, mut preds, pend_is_char, pend_cp, pend_pred)
        }
        item := try self.ReadClassItem(ast, false, cur_i)
        has_pending = true
        pend_is_char = item.is_char
        pend_cp = item.cp
        pend_pred = item.pred_id
    }
    if has_pending {
        try FlushClassAtom(mut ranges, mut preds, pend_is_char, pend_cp, pend_pred)
    }

    var acc := try ast.AddSortedRanges(ranges.ItemsMut())
    if ranges.Len() == 0 && preds.Len() > 0 {
        acc = preds[0]
        for k in 1..preds.Len() {
            acc = try ast.AddPred(MakePred(PredKind.Union, acc, preds[k], false))
        }
    } else {
        for k in 0..preds.Len() {
            acc = try ast.AddPred(MakePred(PredKind.Union, acc, preds[k], false))
        }
    }
    if cur_i {
        acc = try ast.AddPred(MakePred(PredKind.Fold, acc, 0, self.flags.IsUnicode()))
    }
    if negated {
        acc = try ast.AddPred(MakePred(PredKind.Not, acc, 0, false))
    }
    return acc
}

FlushClassAtom(
    ranges: mut List[Range],
    preds: mut List[int],
    is_char: bool,
    cp: u32,
    pred_id: int,
): OutOfMemory!void {
    if is_char {
        try ranges.Push(Range(lo: cp, hi: cp))
    } else if pred_id >= 0 {
        try preds.Push(pred_id)
    }
}

// ParseVClassBody parses an ES2024 unicodeSets ClassSetExpression inside '[' ... ']'.
Parser.ParseVClassBody(
    mut self,
    ast: mut Ast,
    negated: bool,
    cur_i: bool,
    start_pos: int,
): Error!ClassAtom {
    if self.depth >= MaxPatternDepth {
        fail InvalidPattern(reason: "character class nesting too deep", at: start_pos)
    }
    self.depth += 1
    res := try self.ParseVClassExpr(ast, negated, cur_i, start_pos)
    self.depth -= 1
    return res
}

Parser.ParseVClassExpr(
    mut self,
    ast: mut Ast,
    negated: bool,
    cur_i: bool,
    start_pos: int,
): Error!ClassAtom {
    var mode := 0 // 0=unset, 1=union, 2=inter (&&), 3=diff (--)
    var pred_acc := try ast.AddPred(MakePred(PredKind.Empty, 0, 0, false))
    var str_acc := try ast.AddStrPred(MakeStrPred(StrKind.Empty, 0, 0, false))
    var has_strings := false
    var may_contain_strings := false
    var first := true

    for {
        if self.pos >= self.units.Len() {
            fail InvalidPattern(reason: "unterminated character class", at: start_pos)
        }
        ch := self.units[self.pos]
        if ch == u16(b']') {
            self.pos += 1
            break
        }
        if !first && (mode == 0 || mode == 2) && self.MatchDouble(u16(b'&')) {
            if self.pos >= self.units.Len() || self.units[self.pos] == u16(b']') {
                fail InvalidPattern(
                    reason: "expected operand after '&&' in character class",
                    at: self.pos,
                )
            }
            mode = 2
            rhs := try self.ReadVTerm(ast, cur_i)
            pred_acc = try ast.AddPred(MakePred(PredKind.Inter, pred_acc, rhs.pred_id, false))
            str_acc = try ast.AddStrPred(MakeStrPred(StrKind.Inter, str_acc, rhs.str_id, false))
            has_strings = has_strings && rhs.has_strings
            may_contain_strings = may_contain_strings && rhs.may_contain_strings
            continue
        }
        if !first && (mode == 0 || mode == 3) && self.MatchDouble(u16(b'-')) {
            if self.pos >= self.units.Len() || self.units[self.pos] == u16(b']') {
                fail InvalidPattern(
                    reason: "expected operand after '--' in character class",
                    at: self.pos,
                )
            }
            mode = 3
            rhs := try self.ReadVTerm(ast, cur_i)
            pred_acc = try ast.AddPred(MakePred(PredKind.Diff, pred_acc, rhs.pred_id, false))
            str_acc = try ast.AddStrPred(MakeStrPred(StrKind.Diff, str_acc, rhs.str_id, false))
            continue
        }
        if !first && self.MatchDouble(u16(b'&')) {
            fail InvalidPattern(
                reason: "cannot mix '&&' and '--' in character class without brackets",
                at: self.pos - 2,
            )
        }
        if !first && self.MatchDouble(u16(b'-')) {
            fail InvalidPattern(
                reason: "cannot mix '&&' and '--' in character class without brackets",
                at: self.pos - 2,
            )
        }
        if !first && mode >= 2 {
            fail InvalidPattern(
                reason: "unexpected operand in set-operation character class",
                at: self.pos,
            )
        }
        if !first {
            mode = 1
        }
        op := try self.ReadVUnionItem(ast, cur_i)
        if first {
            pred_acc = op.pred_id
            str_acc = op.str_id
            has_strings = op.has_strings
            may_contain_strings = op.may_contain_strings
            first = false
        } else {
            pred_acc = try ast.AddPred(MakePred(PredKind.Union, pred_acc, op.pred_id, false))
            if op.has_strings {
                str_acc = try ast.AddStrPred(MakeStrPred(StrKind.Union, str_acc, op.str_id, false))
                has_strings = true
            }
            may_contain_strings = may_contain_strings || op.may_contain_strings
        }
    }

    if negated {
        if may_contain_strings {
            fail InvalidPattern(
                reason: "negated character class cannot contain strings",
                at: start_pos,
            )
        }
        pred_acc = try ast.AddPred(MakePred(PredKind.Not, pred_acc, 0, false))
        has_strings = false
        may_contain_strings = false
    }
    return ClassAtom(
        pred_id: pred_acc,
        str_id: str_acc,
        has_strings,
        may_contain_strings,
        ..zero
    )
}

Parser.MatchDouble(mut self, u: u16): bool {
    if self.pos + 1 < self.units.Len() && self.units[self.pos] == u && self.units[self.pos + 1] == u {
        self.pos += 2
        return true
    }
    return false
}

Parser.ReadVTerm(mut self, ast: mut Ast, cur_i: bool): Error!ClassAtom {
    if self.pos >= self.units.Len() || self.units[self.pos] == u16(b']') {
        fail InvalidPattern(reason: "expected operand in character class", at: self.pos)
    }
    if self.units[self.pos] == u16(b'[') {
        sp := self.pos
        self.pos += 1
        var neg := false
        if self.pos < self.units.Len() && self.units[self.pos] == u16(b'^') {
            neg = true
            self.pos += 1
        }
        return try self.ParseVClassBody(ast, neg, cur_i, sp)
    }
    return try self.ReadVUnionItem(ast, cur_i)
}

Parser.ReadVUnionItem(mut self, ast: mut Ast, cur_i: bool): Error!ClassAtom {
    ch := self.units[self.pos]
    if ch == u16(b'[') {
        sp := self.pos
        self.pos += 1
        var neg := false
        if self.pos < self.units.Len() && self.units[self.pos] == u16(b'^') {
            neg = true
            self.pos += 1
        }
        return try self.ParseVClassBody(ast, neg, cur_i, sp)
    }
    if self.IsReservedDoublePunct(self.pos) {
        fail InvalidPattern(
            reason: "reserved double punctuator in v-mode character class",
            at: self.pos,
        )
    }
    if ch == u16(b'\\') && self.pos + 1 < self.units.Len() && self.units[self.pos + 1] == u16(b'q') {
        return try self.ParseStringDisjunction(ast, cur_i)
    }
    left := try self.ReadClassItem(ast, true, cur_i)
    if left.is_char && self.pos < self.units.Len() && self.units[self.pos] == u16(b'-') {
        if self.pos + 1 < self.units.Len() && self.units[self.pos + 1] == u16(b'-') {
            return try self.WrapVScalar(ast, left.cp, cur_i)
        }
        dash_pos := self.pos
        self.pos += 1
        if self.pos >= self.units.Len() || self.units[self.pos] == u16(b']') {
            fail InvalidPattern(reason: "unexpected '-' in v-mode character class", at: dash_pos)
        }
        right := try self.ReadClassItem(ast, true, cur_i)
        if !right.is_char {
            fail InvalidPattern(reason: "invalid character range endpoint", at: dash_pos)
        }
        if right.cp < left.cp {
            fail InvalidPattern(reason: "range out of order in character class", at: dash_pos)
        }
        var rs: [1]Range = [Range(lo: left.cp, hi: right.cp)]
        var p := try ast.AddSortedRanges(mut rs)
        if cur_i {
            p = try ast.AddPred(MakePred(PredKind.Fold, p, 0, true))
        }
        empty_str := try ast.AddStrPred(MakeStrPred(StrKind.Empty, 0, 0, false))
        return ClassAtom(pred_id: p, str_id: empty_str, ..zero)
    }
    if left.is_char {
        return try self.WrapVScalar(ast, left.cp, cur_i)
    }
    return left
}

Parser.WrapVScalar(mut self, ast: mut Ast, cp: u32, cur_i: bool): Error!ClassAtom {
    var rs: [1]Range = [Range(lo: cp, hi: cp)]
    var p := try ast.AddSortedRanges(mut rs)
    if cur_i {
        p = try ast.AddPred(MakePred(PredKind.Fold, p, 0, true))
    }
    empty_str := try ast.AddStrPred(MakeStrPred(StrKind.Empty, 0, 0, false))
    return ClassAtom(pred_id: p, str_id: empty_str, ..zero)
}

Parser.IsReservedDoublePunct(&self, i: int): bool {
    if i + 1 >= self.units.Len() {
        return false
    }
    a := self.units[i]
    b := self.units[i + 1]
    if a != b {
        return false
    }
    return a == u16(b'&') || a == u16(b'!') || a == u16(b'#') || a == u16(b'$') ||
        a == u16(b'%') || a == u16(b'*') || a == u16(b'+') || a == u16(b',') ||
        a == u16(b'.') || a == u16(b':') || a == u16(b';') || a == u16(b'<') ||
        a == u16(b'=') || a == u16(b'>') || a == u16(b'?') || a == u16(b'@') ||
        a == u16(b'^') || a == u16(b'`') || a == u16(b'~')
}

// ParseStringDisjunction parses \q{alt1|alt2|...} inside a v-mode ClassSet.
Parser.ParseStringDisjunction(mut self, ast: mut Ast, cur_i: bool): Error!ClassAtom {
    qpos := self.pos
    self.pos += 2 // skip \q
    if self.pos >= self.units.Len() || self.units[self.pos] != u16(b'{') {
        fail InvalidPattern(reason: "expected '{' after \\q", at: qpos)
    }
    self.pos += 1
    a := ast.arena
    var single_ranges := List[Range].New(a)
    span_start := ast.str_spans.Len()
    var may_str := false

    var cur_units := List[u16].New(a)
    var cur_scalars := 0
    for {
        if self.pos >= self.units.Len() {
            fail InvalidPattern(reason: "unterminated \\q{...} string literal", at: qpos)
        }
        u := self.units[self.pos]
        if u == u16(b'|') || u == u16(b'}') {
            if cur_scalars == 1 {
                r := ReadScalarFwd(cur_units.Items(), 0, true)
                try single_ranges.Push(Range(lo: r.cp, hi: r.cp))
            } else {
                may_str = true
                sp := try ast.AddLiteralStr(cur_units.Items())
                try ast.str_spans.Push(sp)
            }
            cur_units.Clear()
            cur_scalars = 0
            self.pos += 1
            if u == u16(b'}') {
                break
            }
            continue
        }
        if IsVSyntaxChar(u) && u != u16(b'\\') {
            fail InvalidPattern(reason: "unescaped syntax character inside \\q{...}", at: self.pos)
        }
        cp := try self.ReadClassEscapeOrUnit(true)
        cur_scalars += 1
        try AppendScalarUtf16(mut cur_units, cp)
    }

    var pred_id := try ast.AddSortedRanges(single_ranges.ItemsMut())
    if cur_i && single_ranges.Len() > 0 {
        pred_id = try ast.AddPred(MakePred(PredKind.Fold, pred_id, 0, true))
    }
    span_cnt := ast.str_spans.Len() - span_start
    var str_id := try ast.AddStrPred(MakeStrPred(StrKind.Empty, 0, 0, false))
    if span_cnt > 0 {
        str_id = try ast.AddStrPred(MakeStrPred(StrKind.Literals, span_start, span_cnt, false))
    }
    return ClassAtom(
        pred_id,
        str_id,
        has_strings: span_cnt > 0,
        may_contain_strings: may_str,
        ..zero
    )
}

AppendScalarUtf16(dst: mut List[u16], cp: u32): OutOfMemory!void {
    if cp <= 0xFFFF {
        try dst.Push(Trunc[u16](cp))
        return
    }
    v := cp - 0x10000
    try dst.Push(Trunc[u16](0xD800 + (v >> 10)))
    try dst.Push(Trunc[u16](0xDC00 + (v & 0x3FF)))
}

IsVSyntaxChar(u: u16): bool {
    return u == u16(b'(') || u == u16(b')') || u == u16(b'[') || u == u16(b']') ||
        u == u16(b'{') || u == u16(b'}') || u == u16(b'/') || u == u16(b'-') ||
        u == u16(b'\\') || u == u16(b'|')
}

// ReadClassItem reads one scalar or built-in/Unicode class escape inside [...].
Parser.ReadClassItem(mut self, ast: mut Ast, v_mode: bool, cur_i: bool): Error!ClassAtom {
    u := self.units[self.pos]
    if v_mode && IsVSyntaxChar(u) && u != u16(b'\\') {
        fail InvalidPattern(
            reason: "unescaped syntax character in v-mode character class",
            at: self.pos,
        )
    }
    if u != u16(b'\\') {
        r := ReadScalarFwd(self.units, self.pos, self.flags.IsUnicode())
        self.pos = r.next
        return ClassAtom(is_char: true, cp: r.cp, pred_id: -1, str_id: -1, ..zero)
    }
    if self.pos + 1 >= self.units.Len() {
        fail InvalidPattern(reason: "trailing backslash in character class", at: self.pos)
    }
    esc := self.units[self.pos + 1]
    if esc == u16(b'd') || esc == u16(b'D') || esc == u16(b'w') || esc == u16(b'W') || esc == u16(b's') || esc == u16(b'S') {
        self.pos += 2
        p := try BuildBuiltinClassPred(ast, esc, cur_i, self.flags.IsUnicode())
        estr := try ast.AddStrPred(MakeStrPred(StrKind.Empty, 0, 0, false))
        return ClassAtom(pred_id: p, str_id: estr, ..zero)
    }
    if (esc == u16(b'p') || esc == u16(b'P')) && self.flags.IsUnicode() {
        return try self.ParsePropEscapeAtom(ast, esc == u16(b'P'), v_mode, cur_i)
    }
    cp := try self.ReadClassEscapeOrUnit(v_mode)
    return ClassAtom(is_char: true, cp, pred_id: -1, str_id: -1, ..zero)
}

BuildBuiltinClassPred(ast: mut Ast, esc: u16, cur_i: bool, unicode_mode: bool): Error!int {
    var p: int = -1
    if esc == u16(b'd') || esc == u16(b'D') {
        p = try ast.AddPred(MakePred(PredKind.Digit, 0, 0, false))
        if esc == u16(b'D') {
            p = try ast.AddPred(MakePred(PredKind.Not, p, 0, false))
        }
        return p
    }
    if esc == u16(b's') || esc == u16(b'S') {
        p = try ast.AddPred(MakePred(PredKind.Space, 0, 0, false))
        if esc == u16(b'S') {
            p = try ast.AddPred(MakePred(PredKind.Not, p, 0, false))
        }
        return p
    }
    extra_i := cur_i && unicode_mode
    p = try ast.AddPred(MakePred(PredKind.Word, 0, 0, extra_i))
    if esc == u16(b'W') {
        p = try ast.AddPred(MakePred(PredKind.Not, p, 0, false))
    }
    return p
}

Parser.ParsePropEscapeAtom(
    mut self,
    ast: mut Ast,
    negate: bool,
    v_mode: bool,
    cur_i: bool,
): Error!ClassAtom {
    ppos := self.pos
    self.pos += 2
    if self.pos >= self.units.Len() || self.units[self.pos] != u16(b'{') {
        fail InvalidPattern(reason: "expected '{' after \\p or \\P", at: ppos)
    }
    self.pos += 1
    var name_units := List[u16].New(ast.arena)
    for self.pos < self.units.Len() && self.units[self.pos] != u16(b'}') {
        u := self.units[self.pos]
        if u > 0x7F {
            fail InvalidPattern(reason: "non-ASCII character in property name", at: self.pos)
        }
        try name_units.Push(u)
        self.pos += 1
    }
    if self.pos >= self.units.Len() {
        fail InvalidPattern(reason: "unterminated \\p{...}", at: ppos)
    }
    self.pos += 1
    name_str := try Utf16AsciiStr(ast.arena, name_units.Items())
    parsed := ParseUnicodeProp(name_str, v_mode && !negate)
    if !parsed.ok {
        fail InvalidPattern(reason: "unknown Unicode property name", at: ppos)
    }
    if parsed.prop.kind == PropKind.StringProp {
        if negate {
            fail InvalidPattern(
                reason: "Unicode property of strings cannot be negated with \\P",
                at: ppos,
            )
        }
        var sp := MakeStrPred(StrKind.Prop, 0, 0, false)
        sp.str_prop = parsed.prop.str_kind
        str_id := try ast.AddStrPred(sp)
        var pred_id := try ast.AddPred(MakePred(PredKind.Empty, 0, 0, false))
        if parsed.prop.str_kind == StrPropKind.BasicEmoji || parsed.prop.str_kind == StrPropKind.RgiEmoji {
            var cp := MakePred(PredKind.Prop, 0, 0, false)
            cp.prop = UnicodeProp(
                kind: PropKind.Binary,
                bin: text.Property.EmojiPresentation,
                script: text.Script.Unknown,
                ..zero
            )
            pred_id = try ast.AddPred(cp)
        }
        return ClassAtom(
            pred_id,
            str_id,
            has_strings: true,
            may_contain_strings: true,
            ..zero
        )
    }
    var cp := MakePred(PredKind.Prop, 0, 0, false)
    cp.prop = parsed.prop
    var pred_id := try ast.AddPred(cp)
    if v_mode {
        if cur_i {
            pred_id = try ast.AddPred(MakePred(PredKind.Fold, pred_id, 0, true))
        }
        if negate {
            pred_id = try ast.AddPred(MakePred(PredKind.Not, pred_id, 0, false))
        }
    } else if negate {
        pred_id = try ast.AddPred(MakePred(PredKind.Not, pred_id, 0, false))
    }
    empty_str := try ast.AddStrPred(MakeStrPred(StrKind.Empty, 0, 0, false))
    return ClassAtom(pred_id, str_id: empty_str, ..zero)
}

Utf16AsciiStr(a: &Arena, units: []u16): OutOfMemory!str from a {
    var t := Text.New(a)
    for u in units {
        try t.PushChar(Cast[char](u32(u)))
    }
    return t.Done()
}

// ReadClassEscapeOrUnit parses one scalar inside [...] or \q{...}.
Parser.ReadClassEscapeOrUnit(mut self, v_mode: bool): Error!u32 {
    u := self.units[self.pos]
    if u != u16(b'\\') {
        r := ReadScalarFwd(self.units, self.pos, self.flags.IsUnicode())
        self.pos = r.next
        return r.cp
    }
    esc_pos := self.pos
    if self.pos + 1 >= self.units.Len() {
        fail InvalidPattern(reason: "trailing backslash", at: esc_pos)
    }
    self.pos += 1
    e := self.units[self.pos]
    self.pos += 1
    if e == u16(b'b') {
        return 0x08
    }
    if e == u16(b'f') {
        return 0x0C
    }
    if e == u16(b'n') {
        return 0x0A
    }
    if e == u16(b'r') {
        return 0x0D
    }
    if e == u16(b't') {
        return 0x09
    }
    if e == u16(b'v') {
        return 0x0B
    }
    if e == u16(b'-') {
        return u32(b'-')
    }
    if e == u16(b'c') {
        if self.pos < self.units.Len() {
            cc := self.units[self.pos]
            if (cc >= u16(b'a') && cc <= u16(b'z')) || (cc >= u16(b'A') && cc <= u16(b'Z')) {
                self.pos += 1
                return u32(cc) % 32
            }
            if !self.flags.IsUnicode() && ((cc >= u16(b'0') && cc <= u16(b'9')) || cc == u16(b'_')) {
                self.pos += 1
                return u32(cc) % 32
            }
        }
        if self.flags.IsUnicode() {
            fail InvalidPattern(reason: "invalid \\c control escape", at: esc_pos)
        }
        return u32(b'c')
    }
    if e == u16(b'x') {
        if hx := self.TryHexFixed(2) {
            return hx
        }
        if self.flags.IsUnicode() {
            fail InvalidPattern(reason: "invalid \\x hex escape", at: esc_pos)
        }
        return u32(b'x')
    }
    if e == u16(b'u') {
        return try self.ReadUnicodeEscape(esc_pos)
    }
    if e >= u16(b'0') && e <= u16(b'9') {
        if e == u16(b'0') && (self.pos >= self.units.Len() || self.units[self.pos] < u16(b'0') || self.units[self.pos] > u16(b'9')) {
            return 0
        }
        if self.flags.IsUnicode() {
            fail InvalidPattern(
                reason: "invalid decimal escape inside character class",
                at: esc_pos,
            )
        }
        var val := u32(e - u16(b'0'))
        if e <= u16(b'7') {
            for _ in 0..2 {
                if self.pos < self.units.Len() && self.units[self.pos] >= u16(b'0') && self.units[self.pos] <= u16(b'7') {
                    next_val := val * 8 + u32(self.units[self.pos] - u16(b'0'))
                    if next_val > 255 {
                        break
                    }
                    val = next_val
                    self.pos += 1
                } else {
                    break
                }
            }
        }
        return val
    }
    if e == u16(b'k') && !self.flags.IsUnicode() {
        // As outside a class, \k is a plain k only in a pattern naming no
        // group (ECMA-262 Annex B).
        self.saw_k = true
        if self.named_k {
            fail InvalidPattern(reason: "invalid \\k escape inside character class", at: esc_pos)
        }
    }
    if v_mode {
        if IsVSyntaxChar(e) || IsClassSetPunctuator(e) {
            return u32(e)
        }
        fail InvalidPattern(reason: "invalid escape in v-mode character class", at: esc_pos)
    }
    if self.flags.IsUnicode() {
        if IsSyntaxEscape(e) || e == u16(b'/') {
            return u32(e)
        }
        fail InvalidPattern(reason: "invalid identity escape in u mode", at: esc_pos)
    }
    return u32(e)
}

IsClassSetPunctuator(u: u16): bool {
    return u == u16(b'&') || u == u16(b'-') || u == u16(b'!') || u == u16(b'#') ||
        u == u16(b'%') || u == u16(b',') || u == u16(b':') || u == u16(b';') ||
        u == u16(b'<') || u == u16(b'=') || u == u16(b'>') || u == u16(b'@') ||
        u == u16(b'`') || u == u16(b'~') || u == u16(b'^') || u == u16(b'$') ||
        u == u16(b'*') || u == u16(b'+') || u == u16(b'.') || u == u16(b'?')
}

IsSyntaxEscape(e: u16): bool {
    return e == u16(b'^') || e == u16(b'$') || e == u16(b'\\') || e == u16(b'.') ||
        e == u16(b'*') || e == u16(b'+') || e == u16(b'?') || e == u16(b'(') ||
        e == u16(b')') || e == u16(b'[') || e == u16(b']') || e == u16(b'{') ||
        e == u16(b'}') || e == u16(b'|')
}

// ReadUnicodeEscape parses \uHHHH (with surrogate-pair coalescing under u/v) or \u{H...}.
Parser.ReadUnicodeEscape(mut self, esc_pos: int): Error!u32 {
    if self.pos < self.units.Len() && self.units[self.pos] == u16(b'{') {
        if !self.flags.IsUnicode() {
            return u32(b'u')
        }
        self.pos += 1
        var val: u32 = 0
        var digits := 0
        for self.pos < self.units.Len() && self.units[self.pos] != u16(b'}') {
            d := HexDigit(self.units[self.pos])
            if d < 0 {
                fail InvalidPattern(reason: "invalid \\u{...} hex digit", at: self.pos)
            }
            val = (val << 4) | Trunc[u32](d)
            if val > 0x10FFFF {
                fail InvalidPattern(reason: "Unicode code point out of range", at: esc_pos)
            }
            digits += 1
            self.pos += 1
        }
        if digits == 0 || self.pos >= self.units.Len() {
            fail InvalidPattern(reason: "invalid \\u{...} escape", at: esc_pos)
        }
        self.pos += 1
        return val
    }
    if hx := self.TryHexFixed(4) {
        if self.flags.IsUnicode() && hx >= 0xD800 && hx <= 0xDBFF {
            if self.pos + 5 < self.units.Len() && self.units[self.pos] == u16(b'\\') && self.units[self.pos + 1] == u16(b'u') && self.units[self.pos + 2] != u16(b'{') {
                saved := self.pos
                self.pos += 2
                if lo := self.TryHexFixed(4) {
                    if lo >= 0xDC00 && lo <= 0xDFFF {
                        return 0x10000 + ((hx - 0xD800) << 10) + (lo - 0xDC00)
                    }
                }
                self.pos = saved
            }
        }
        return hx
    }
    if self.flags.IsUnicode() {
        fail InvalidPattern(reason: "invalid \\u escape", at: esc_pos)
    }
    return u32(b'u')
}

Parser.TryHexFixed(mut self, count: int): ?u32 {
    if self.pos + count > self.units.Len() {
        return none
    }
    var val: u32 = 0
    for i in 0..count {
        d := HexDigit(self.units[self.pos + i])
        if d < 0 {
            return none
        }
        val = (val << 4) | Trunc[u32](d)
    }
    self.pos += count
    return some(val)
}

HexDigit(u: u16): i32 {
    if u >= u16(b'0') && u <= u16(b'9') {
        return i32(u - u16(b'0'))
    }
    if u >= u16(b'a') && u <= u16(b'f') {
        return i32(u - u16(b'a') + 10)
    }
    if u >= u16(b'A') && u <= u16(b'F') {
        return i32(u - u16(b'A') + 10)
    }
    return -1
}
