// Why: ECMA-402 Intl.NumberFormat v3 formats rounded decimals into localized
// strings, part slices, unit wrappers, and numeric ranges; keeping formatting
// separate from CLDR lookup and option resolution keeps each file concise.
//
// What: affix emission, sign selection, FormatCoreParts, WrapUnitParts, and
// NumberFormat's FormatToParts, FormatDecimal, FormatF64, FormatI64,
// FormatRange, and FormatRangeToParts methods.
//
// How: applies DecVal rounding and plural-sensitive compact/currency/unit
// pattern expansion, transliterates digits into the resolved numbering system,
// and emits structured NumberPart slices.

import plural
import std.text

// Emits a CLDR currency/percent affix template into `parts`, substituting `¤` -> currency and `%` -> percentSign,
// and unquoting single-quoted CLDR literals.
EmitAffix(
    a: &Arena into parts,
    parts: mut List[NumberPart],
    tmpl: str,
    curr_str: str,
    pct_str: str,
    minus_str: str,
    src: PartSource,
): OutOfMemory!void {
    b := tmpl.AsBytes()
    var lit := Text.New(a)
    var i := 0
    for i < b.Len() {
        c := b[i]
        if c == b'\'' {
            if i + 1 < b.Len() && b[i + 1] == b'\'' {
                try lit.Push("'")
                i += 2
            } else {
                i += 1
                for i < b.Len() && b[i] != b'\'' {
                    w := Utf8StepNum(b, i)
                    try lit.Push(tmpl[i..i + w])
                    i += w
                }
                if i < b.Len() {
                    i += 1
                }
            }
            continue
        }
        // UTF-8 currency placeholder '¤' is 0xC2 0xA4.
        if c == 0xC2 && i + 1 < b.Len() && b[i + 1] == 0xA4 {
            if lit.Len() > 0 {
                try parts.Push(NumberPart(kind: PartKind.Literal, value: lit.Done(), source: src))
                lit = Text.New(a)
            }
            if curr_str.Len() > 0 {
                try parts.Push(NumberPart(
                    kind: PartKind.Currency,
                    value: try a.Dup(curr_str),
                    source: src,
                ))
            }
            i += 2
            continue
        }
        if c == b'%' {
            if lit.Len() > 0 {
                try parts.Push(NumberPart(kind: PartKind.Literal, value: lit.Done(), source: src))
                lit = Text.New(a)
            }
            try parts.Push(NumberPart(
                kind: PartKind.PercentSign,
                value: try a.Dup(pct_str),
                source: src,
            ))
            i += 1
            continue
        }
        if c == b'-' {
            if lit.Len() > 0 {
                try parts.Push(NumberPart(kind: PartKind.Literal, value: lit.Done(), source: src))
                lit = Text.New(a)
            }
            try parts.Push(NumberPart(
                kind: PartKind.MinusSign,
                value: try a.Dup(minus_str),
                source: src,
            ))
            i += 1
            continue
        }
        w := Utf8StepNum(b, i)
        try lit.Push(tmpl[i..i + w])
        i += w
    }
    if lit.Len() > 0 {
        try parts.Push(NumberPart(kind: PartKind.Literal, value: lit.Done(), source: src))
    }
}

DecideSign(sd: SignDisplay, neg: bool, zero: bool): int {
    return match sd {
        .Never { 0 }
        .Auto { if neg { -1 } else { 0 } }
        .Negative { if neg && !zero { -1 } else { 0 } }
        .Always { if neg { -1 } else { 1 } }
        .ExceptZero { if zero { 0 } else if neg { -1 } else { 1 } }
    }
}

// Formats the core numeric body (sign + integer with grouping + decimal + fraction + optional exponent)
// into `parts`, returning the plain ASCII decimal string (for plural selection) and compact pattern info.
NumberFormat.FormatCoreParts(
    &self,
    a: &Arena into parts,
    parts: mut List[NumberPart],
    val_in: DecVal,
    src: PartSource,
): OutOfMemory!(cat: plural.PluralCategory, compact_pat: str, is_neg: bool) from a {
    var val := val_in
    // Handle NaN and Infinity immediately.
    if val.kind == DecKind.NaN {
        try parts.Push(NumberPart(kind: PartKind.Nan, value: try a.Dup(self.syms.nan), source: src))
        return (cat: plural.PluralCategory.Other, compact_pat: "", is_neg: false)
    }
    if val.kind == DecKind.Infinity {
        sgn := DecideSign(self.opts.sign_display, val.neg, false)
        if sgn < 0 {
            try parts.Push(NumberPart(
                kind: PartKind.MinusSign,
                value: try a.Dup(self.syms.minus),
                source: src,
            ))
        } else if sgn > 0 {
            try parts.Push(NumberPart(
                kind: PartKind.PlusSign,
                value: try a.Dup(self.syms.plus),
                source: src,
            ))
        }
        try parts.Push(NumberPart(
            kind: PartKind.Infinity,
            value: try a.Dup(self.syms.inf),
            source: src,
        ))
        return (cat: plural.PluralCategory.Other, compact_pat: "", is_neg: val.neg)
    }

    // Percent multiplies by 100 before rounding.
    if self.opts.style == NumberStyle.Percent {
        val.ScalePow10(2)
    }

    var sci_exp := 0
    var has_exp := false
    var compact_pat := ""
    var compact_pow := 0

    if self.opts.notation == Notation.Scientific || self.opts.notation == Notation.Engineering {
        has_exp = true
        if !val.IsZero() {
            raw_exp := val.dec_pos - 1
            if self.opts.notation == Notation.Engineering {
                var rem := raw_exp % 3
                if rem < 0 {
                    rem += 3
                }
                sci_exp = raw_exp - rem
            } else {
                sci_exp = raw_exp
            }
            val.ScalePow10(-sci_exp)
        }
    } else if self.opts.notation == Notation.Compact && !val.IsZero() {
        mag_exp := val.dec_pos - 1
        if mag_exp >= 3 {
            is_long := self.opts.compact_display == CompactDisplay.Long
            var try_pow := if mag_exp > 15 { 15 } else { mag_exp }
            var found_c := false
            var c_zeros := 1
            for try_pow >= 3 {
                if ce := LookupCompact(self.prov, self.locale_idx, is_long, try_pow, 5) {
                    compact_pow = try_pow
                    c_zeros = ce.zeros
                    compact_pat = ce.pat
                    found_c = true
                    break
                }
                try_pow -= 1
            }
            if found_c {
                shift := compact_pow - (c_zeros - 1)
                val.ScalePow10(-shift)
            }
        }
    }

    // Apply ECMA-402 v3 rounding.
    rounded := val.ApplyRounding(
        self.opts.use_frac_digits, self.opts.min_frac_digits, self.opts.max_frac_digits,
        self.opts.use_sig_digits, self.opts.min_sig_digits, self.opts.max_sig_digits,
        self.opts.rounding_increment, self.opts.rounding_mode,
        self.opts.rounding_priority, self.opts.trailing_zero_display,
    )

    // Handle scientific carry (e.g. 9.999 -> 10.0 -> 1.0E1).
    var final_val := rounded
    if has_exp && !final_val.IsZero() {
        if self.opts.notation == Notation.Scientific && final_val.dec_pos > 1 {
            sci_exp += final_val.dec_pos - 1
            final_val.ScalePow10(-(final_val.dec_pos - 1))
        } else if self.opts.notation == Notation.Engineering && final_val.dec_pos > 3 {
            sci_exp += 3
            final_val.ScalePow10(-3)
        }
    }

    // Re-select plural-sensitive compact pattern after rounding.
    raw_dec := try final_val.RawDecimalStr(a, self.opts.min_int_digits)
    pr := plural.PluralRules.New(self.prov, self.lang, plural.PluralType.Cardinal)
    cat := pr.SelectDecimal(raw_dec)
    if compact_pow >= 3 {
        is_long := self.opts.compact_display == CompactDisplay.Long
        if ce := LookupCompact(self.prov, self.locale_idx, is_long, compact_pow, cat.Code()) {
            compact_pat = ce.pat
        }
    }

    is_zero := final_val.IsZero()
    sgn := DecideSign(self.opts.sign_display, final_val.neg, is_zero)
    use_acct_neg := self.opts.style == NumberStyle.Currency && self.opts.currency_sign == CurrencySign.Accounting && sgn < 0

    // Currency / Percent prefix.
    var curr_str := ""
    if self.opts.style == NumberStyle.Currency {
        curr_str = LookupCurrencyDisplay(
            self.prov,
            self.locale_idx,
            self.opts.currency,
            self.opts.currency_display,
            cat,
        )
    }

    if self.opts.style == NumberStyle.Currency && self.opts.currency_display != CurrencyDisplay.Name {
        cpat := if self.opts.currency_sign == CurrencySign.Accounting { self.curr_acct } else { self.curr_std }
        sp := SplitSubpattern(cpat, sgn < 0)
        if use_acct_neg && sp.has_neg_sub {
            try EmitAffix(a, parts, sp.prefix, curr_str, self.syms.percent, self.syms.minus, src)
        } else {
            if sgn < 0 {
                try parts.Push(NumberPart(
                    kind: PartKind.MinusSign,
                    value: try a.Dup(self.syms.minus),
                    source: src,
                ))
            } else if sgn > 0 {
                try parts.Push(NumberPart(
                    kind: PartKind.PlusSign,
                    value: try a.Dup(self.syms.plus),
                    source: src,
                ))
            }
            try EmitAffix(a, parts, sp.prefix, curr_str, self.syms.percent, self.syms.minus, src)
        }
    } else {
        if sgn < 0 {
            try parts.Push(NumberPart(
                kind: PartKind.MinusSign,
                value: try a.Dup(self.syms.minus),
                source: src,
            ))
        } else if sgn > 0 {
            try parts.Push(NumberPart(
                kind: PartKind.PlusSign,
                value: try a.Dup(self.syms.plus),
                source: src,
            ))
        }
        if self.opts.style == NumberStyle.Percent {
            sp := SplitSubpattern(self.pct_pat, false)
            if sp.prefix.Len() > 0 {
                try EmitAffix(a, parts, sp.prefix, "", self.syms.percent, self.syms.minus, src)
            }
        }
    }

    // Split raw_dec into integer and fraction substrings.
    rb := raw_dec.AsBytes()
    var dot := rb.Len()
    for i in 0..rb.Len() {
        if rb[i] == b'.' {
            dot = i
            break
        }
    }
    int_ascii := raw_dec[0..dot]
    frac_ascii := if dot < rb.Len() { raw_dec[dot + 1..rb.Len()] } else { "" }

    // Decide whether to apply grouping separators.
    do_group := match self.opts.use_grouping {
        .False { false }
        .Always { int_ascii.Len() > self.primary_group }
        .Min2 { int_ascii.Len() >= self.primary_group + 2 }
        .Auto {
            if self.opts.notation == Notation.Compact {
                int_ascii.Len() >= self.primary_group + 2
            } else {
                int_ascii.Len() >= self.primary_group + self.min_grouping
            }
        }
    }

    if !do_group {
        int_tr := try TransliterateDigits(a, self.prov, self.ns, int_ascii)
        try parts.Push(NumberPart(kind: PartKind.Integer, value: int_tr, source: src))
    } else {
        // The last separator precedes the primary group. Earlier groups
        // are all secondary width except the leading, possibly short one.
        n_int := int_ascii.Len()
        last := n_int - self.primary_group
        var pos := (last - 1) % self.secondary_group + 1
        var prev := 0
        for pos <= last {
            seg := try TransliterateDigits(a, self.prov, self.ns, int_ascii[prev..pos])
            try parts.Push(NumberPart(kind: PartKind.Integer, value: seg, source: src))
            try parts.Push(NumberPart(
                kind: PartKind.Group,
                value: try a.Dup(self.syms.group),
                source: src,
            ))
            prev = pos
            pos += self.secondary_group
        }
        tail := try TransliterateDigits(a, self.prov, self.ns, int_ascii[prev..n_int])
        try parts.Push(NumberPart(kind: PartKind.Integer, value: tail, source: src))
    }

    if frac_ascii.Len() > 0 {
        try parts.Push(NumberPart(
            kind: PartKind.Decimal,
            value: try a.Dup(self.syms.decimal),
            source: src,
        ))
        frac_tr := try TransliterateDigits(a, self.prov, self.ns, frac_ascii)
        try parts.Push(NumberPart(kind: PartKind.Fraction, value: frac_tr, source: src))
    }

    // Scientific / Engineering exponent.
    if has_exp {
        try parts.Push(NumberPart(
            kind: PartKind.ExponentSeparator,
            value: try a.Dup(self.syms.exp),
            source: src,
        ))
        var abs_e := sci_exp
        if sci_exp < 0 {
            try parts.Push(NumberPart(
                kind: PartKind.ExponentMinusSign,
                value: try a.Dup(self.syms.minus),
                source: src,
            ))
            abs_e = -sci_exp
        }
        edec := DecVal.FromI64(i64(abs_e))
        estr := try edec.RawDecimalStr(a, 1)
        etr := try TransliterateDigits(a, self.prov, self.ns, estr)
        try parts.Push(NumberPart(kind: PartKind.ExponentInteger, value: etr, source: src))
    }

    // Compact suffix (or prefix handled via compact_pat text outside 0s).
    if compact_pat.Len() > 0 {
        cb := compact_pat.AsBytes()
        var first0 := -1
        var last0 := -1
        for i in 0..cb.Len() {
            if cb[i] == b'0' {
                if first0 < 0 { first0 = i }
                last0 = i
            }
        }
        if last0 >= 0 && last0 + 1 < cb.Len() {
            suf := compact_pat[last0 + 1..cb.Len()]
            // Split leading whitespace (space or NBSP 0xC2 0xA0) as Literal, rest as Compact.
            sb := suf.AsBytes()
            var ws_end := 0
            for ws_end < sb.Len() {
                if sb[ws_end] == b' ' {
                    ws_end += 1
                } else if sb[ws_end] == 0xC2 && ws_end + 1 < sb.Len() && sb[ws_end + 1] == 0xA0 {
                    ws_end += 2
                } else {
                    break
                }
            }
            if ws_end > 0 {
                try parts.Push(NumberPart(
                    kind: PartKind.Literal,
                    value: try a.Dup(suf[0..ws_end]),
                    source: src,
                ))
            }
            if ws_end < sb.Len() {
                // Unquote single quotes if present.
                var ct := Text.New(a)
                var k := ws_end
                for k < sb.Len() {
                    w := Utf8StepNum(sb, k)
                    if sb[k] != b'\'' {
                        try ct.Push(suf[k..k + w])
                    }
                    k += w
                }
                if ct.Len() > 0 {
                    try parts.Push(NumberPart(
                        kind: PartKind.Compact,
                        value: ct.Done(),
                        source: src,
                    ))
                }
            }
        }
    }

    // Currency / Percent suffix.
    if self.opts.style == NumberStyle.Currency {
        if self.opts.currency_display == CurrencyDisplay.Name {
            try parts.Push(NumberPart(kind: PartKind.Literal, value: " ", source: src))
            try parts.Push(NumberPart(
                kind: PartKind.Currency,
                value: try a.Dup(curr_str),
                source: src,
            ))
        } else {
            cpat := if self.opts.currency_sign == CurrencySign.Accounting { self.curr_acct } else { self.curr_std }
            sp := SplitSubpattern(cpat, use_acct_neg)
            if sp.suffix.Len() > 0 {
                try EmitAffix(
                    a,
                    parts,
                    sp.suffix,
                    curr_str,
                    self.syms.percent,
                    self.syms.minus,
                    src,
                )
            }
        }
    } else if self.opts.style == NumberStyle.Percent {
        sp := SplitSubpattern(self.pct_pat, false)
        if sp.suffix.Len() > 0 {
            try EmitAffix(a, parts, sp.suffix, "", self.syms.percent, self.syms.minus, src)
        }
    }

    return (cat, compact_pat: try a.Dup(compact_pat), is_neg: final_val.neg)
}

// Wraps formatted numeric parts in a CLDR unit pattern (supporting simple and `-per-` compound units).
NumberFormat.WrapUnitParts(
    &self,
    a: &Arena into a,
    core: []NumberPart into a,
    cat: plural.PluralCategory,
    src: PartSource,
): OutOfMemory![]NumberPart from a, core {
    unit := self.opts.unit
    ub := unit.AsBytes()
    // Detect compound unit `<num>-per-<den>` (e.g. "kilometer-per-hour").
    var per_pos := -1
    if ub.Len() > 5 {
        for i in 0..ub.Len() - 4 {
            if ub[i] == b'-' && ub[i + 1] == b'p' && ub[i + 2] == b'e' && ub[i + 3] == b'r' && ub[i + 4] == b'-' {
                per_pos = i
                break
            }
        }
    }
    var pat := ""
    var per_suffix := ""
    if per_pos > 0 {
        num_u := unit[0..per_pos]
        den_u := unit[per_pos + 5..ub.Len()]
        pat = LookupUnitPattern(
            self.prov,
            self.locale_idx,
            num_u,
            self.opts.unit_display,
            cat.Code(),
        )
        per_suffix = LookupUnitPerPattern(self.prov, self.locale_idx, den_u, self.opts.unit_display)
        if per_suffix.Len() == 0 {
            den_pat := LookupUnitPattern(
                self.prov,
                self.locale_idx,
                den_u,
                self.opts.unit_display,
                1,
            )
            if den_pat.Len() > 0 {
                // Strip "{0}" and leading space from denominator pattern.
                var dt := Text.New(a)
                try dt.Push("{0}/")
                db := den_pat.AsBytes()
                var k := 0
                for k < db.Len() {
                    if k + 2 < db.Len() && db[k] == b'{' && db[k + 1] == b'0' && db[k + 2] == b'}' {
                        k += 3
                        if k < db.Len() && db[k] == b' ' {
                            k += 1
                        }
                        continue
                    }
                    w := Utf8StepNum(db, k)
                    try dt.Push(den_pat[k..k + w])
                    k += w
                }
                per_suffix = dt.Done()
            }
        }
    } else {
        pat = LookupUnitPattern(
            self.prov,
            self.locale_idx,
            unit,
            self.opts.unit_display,
            cat.Code(),
        )
    }
    if pat.Len() == 0 {
        var out := List[NumberPart].New(a)
        for p in core {
            try out.Push(p)
        }
        try out.Push(NumberPart(kind: PartKind.Literal, value: " ", source: src))
        try out.Push(NumberPart(kind: PartKind.Unit, value: try a.Dup(unit), source: src))
        return out.Done()[..]
    }

    var out := List[NumberPart].New(a)
    try ApplyUnitTemplate(a, mut out, pat, core, src)
    if per_suffix.Len() > 0 {
        // Wrap current parts into per_suffix's `{0}`.
        cur_parts := out.Done()[..]
        var out2 := List[NumberPart].New(a)
        try ApplyUnitTemplate(a, mut out2, per_suffix, cur_parts, src)
        return out2.Done()[..]
    }
    return out.Done()[..]
}

ApplyUnitTemplate(
    a: &Arena into out,
    out: mut List[NumberPart],
    pat: str,
    core: []NumberPart into out,
    src: PartSource,
): OutOfMemory!void {
    pb := pat.AsBytes()
    var ph := -1
    for i in 0..pb.Len() - 2 {
        if pb[i] == b'{' && pb[i + 1] == b'0' && pb[i + 2] == b'}' {
            ph = i
            break
        }
    }
    if ph < 0 {
        for p in core {
            try out.Push(NumberPart(kind: p.kind, value: try a.Dup(p.value), source: p.source))
        }
        return
    }
    if ph > 0 {
        try PushUnitAffix(a, out, pat[0..ph], src)
    }
    for p in core {
        try out.Push(NumberPart(kind: p.kind, value: try a.Dup(p.value), source: p.source))
    }
    if ph + 3 < pb.Len() {
        try PushUnitAffix(a, out, pat[ph + 3..pb.Len()], src)
    }
}

PushUnitAffix(
    a: &Arena into out,
    out: mut List[NumberPart],
    s: str,
    src: PartSource,
): OutOfMemory!void {
    b := s.AsBytes()
    var lead := 0
    for lead < b.Len() {
        if b[lead] == b' ' {
            lead += 1
        } else if b[lead] == 0xC2 && lead + 1 < b.Len() && b[lead + 1] == 0xA0 {
            lead += 2
        } else {
            break
        }
    }
    var tail := b.Len()
    for tail > lead {
        if b[tail - 1] == b' ' {
            tail -= 1
        } else if tail - 2 >= lead && b[tail - 2] == 0xC2 && b[tail - 1] == 0xA0 {
            tail -= 2
        } else {
            break
        }
    }
    if lead > 0 {
        try out.Push(NumberPart(kind: PartKind.Literal, value: try a.Dup(s[0..lead]), source: src))
    }
    if tail > lead {
        try out.Push(NumberPart(kind: PartKind.Unit, value: try a.Dup(s[lead..tail]), source: src))
    }
    if tail < b.Len() {
        try out.Push(NumberPart(
            kind: PartKind.Literal,
            value: try a.Dup(s[tail..b.Len()]),
            source: src,
        ))
    }
}

// CLDR 47 uses the same currencySpacing rule on both sides of the
// number. A neighboring digit needs a nonbreaking space if the currency
// edge is neither a symbol nor a separator. Inspect the actual scalars
// after digit translation. Existing literal parts already separate them.
EdgeCategory(s: str, last: bool): text.Category {
    var edge := text.Category.Unassigned
    for c in s.Scalars() {
        edge = text.CategoryOf(c)
        if !last {
            break
        }
    }
    return edge
}

NeedsCurrencySpace(currency: str, adjacent: str, prefix: bool): bool {
    if currency.Len() == 0 || EdgeCategory(adjacent, !prefix) != text.Category.DecimalNumber {
        return false
    }
    cat := EdgeCategory(currency, prefix)
    return cat != text.Category.MathSymbol && cat != text.Category.CurrencySymbol &&
        cat != text.Category.ModifierSymbol && cat != text.Category.OtherSymbol &&
        cat != text.Category.SpaceSeparator && cat != text.Category.LineSeparator &&
        cat != text.Category.ParagraphSeparator
}

// The pattern has one currency field. Copy parts only when inserting a
// literal. Its source is the same as the currency's in a formatted range.
SpaceCurrency(
    a: &Arena,
    parts: []NumberPart,
): OutOfMemory![]NumberPart from a, parts *parts into a {
    for i in 1..parts.Len() {
        left := parts[i - 1]
        right := parts[i]
        if (left.kind == PartKind.Currency && NeedsCurrencySpace(left.value, right.value, true)) ||
            (right.kind == PartKind.Currency && NeedsCurrencySpace(
                right.value,
                left.value,
                false,
            )) {
            var out := try List[NumberPart].WithCapacity(a, parts.Len() + 1)
            try out.Extend(parts[0..i])
            try out.Push(NumberPart(kind: PartKind.Literal, value: "\u{a0}", source: left.source))
            try out.Extend(parts[i..])
            return out.Done()[..]
        }
    }
    return parts
}

/// Formats a `DecVal` into structured `NumberPart` tokens (`formatToParts`).
export NumberFormat.FormatToParts(
    &self,
    a: &Arena into a,
    val: DecVal,
): OutOfMemory![]NumberPart from a {
    return try self.FormatPartsWithSource(a, val, PartSource.Shared)
}

NumberFormat.FormatPartsWithSource(
    &self,
    a: &Arena into a,
    val: DecVal,
    src: PartSource,
): OutOfMemory![]NumberPart from a {
    var core := List[NumberPart].New(a)
    meta := try self.FormatCoreParts(a, mut core, val, src)
    core_slice := core.Done()[..]
    if self.opts.style == NumberStyle.Unit && self.opts.unit.Len() > 0 && val.kind == DecKind.Finite {
        return try self.WrapUnitParts(a, core_slice, meta.cat, src)
    }
    if self.opts.style == NumberStyle.Currency && self.opts.currency_display != CurrencyDisplay.Name {
        return try SpaceCurrency(a, core_slice)
    }
    return core_slice
}

JoinParts(a: &Arena, parts: []NumberPart): OutOfMemory!str from a {
    var t := Text.New(a)
    for p in parts {
        try t.Push(p.value)
    }
    return t.Done()
}

/// Formats an exact `DecVal` into a localized string.
export NumberFormat.FormatDecimal(&self, a: &Arena into a, val: DecVal): OutOfMemory!str from a {
    parts := try self.FormatToParts(a, val)
    return try JoinParts(a, parts)
}

/// Formats an IEEE-754 `f64` into a localized string.
export NumberFormat.FormatF64(&self, a: &Arena into a, x: f64): OutOfMemory!str from a {
    return try self.FormatDecimal(a, DecVal.FromF64(x))
}

/// Formats an IEEE-754 `f64` into structured `NumberPart` tokens.
export NumberFormat.FormatF64ToParts(
    &self,
    a: &Arena into a,
    x: f64,
): OutOfMemory![]NumberPart from a {
    return try self.FormatToParts(a, DecVal.FromF64(x))
}

/// Formats a signed 64-bit integer into a localized string.
export NumberFormat.FormatI64(&self, a: &Arena into a, n: i64): OutOfMemory!str from a {
    return try self.FormatDecimal(a, DecVal.FromI64(n))
}

/// Formats a signed 64-bit integer into structured `NumberPart` tokens.
export NumberFormat.FormatI64ToParts(
    &self,
    a: &Arena into a,
    n: i64,
): OutOfMemory![]NumberPart from a {
    return try self.FormatToParts(a, DecVal.FromI64(n))
}

/// ECMA-402 `Intl.NumberFormat.prototype.formatRangeToParts(start, end)`.
export NumberFormat.FormatRangeToParts(
    &self,
    a: &Arena into a,
    start: DecVal,
    end: DecVal,
): OutOfMemory![]NumberPart from a {
    p1 := try self.FormatPartsWithSource(a, start, PartSource.StartRange)
    p2 := try self.FormatPartsWithSource(a, end, PartSource.EndRange)
    s1 := try JoinParts(a, p1)
    s2 := try JoinParts(a, p2)
    if s1 == s2 {
        // Collapse to approximatelySign + shared parts per ECMA-402 FormatNumericRangeToParts.
        var out := List[NumberPart].New(a)
        try out.Push(NumberPart(
            kind: PartKind.ApproximatelySign,
            value: try a.Dup(self.syms.approx),
            source: PartSource.Shared,
        ))
        for p in p1 {
            try out.Push(NumberPart(kind: p.kind, value: p.value, source: PartSource.Shared))
        }
        return out.Done()[..]
    }
    var out := List[NumberPart].New(a)
    rpat := self.range_pat
    rb := rpat.AsBytes()
    var i := 0
    for i < rb.Len() {
        if i + 2 < rb.Len() && rb[i] == b'{' && rb[i + 1] == b'0' && rb[i + 2] == b'}' {
            for p in p1 {
                try out.Push(p)
            }
            i += 3
            continue
        }
        if i + 2 < rb.Len() && rb[i] == b'{' && rb[i + 1] == b'1' && rb[i + 2] == b'}' {
            for p in p2 {
                try out.Push(p)
            }
            i += 3
            continue
        }
        lit_start := i
        for i < rb.Len() {
            if i + 2 < rb.Len() && rb[i] == b'{' && (rb[i + 1] == b'0' || rb[i + 1] == b'1') && rb[i + 2] == b'}' {
                break
            }
            i += 1
        }
        try out.Push(NumberPart(
            kind: PartKind.Literal,
            value: try a.Dup(rpat[lit_start..i]),
            source: PartSource.Shared,
        ))
    }
    return out.Done()[..]
}

/// ECMA-402 `Intl.NumberFormat.prototype.formatRange(start, end)` on `DecVal`.
export NumberFormat.FormatRange(
    &self,
    a: &Arena into a,
    start: DecVal,
    end: DecVal,
): OutOfMemory!str from a {
    parts := try self.FormatRangeToParts(a, start, end)
    return try JoinParts(a, parts)
}

/// Convenience: `formatRange` on `f64` values.
export NumberFormat.FormatF64Range(
    &self,
    a: &Arena into a,
    start: f64,
    end: f64,
): OutOfMemory!str from a {
    return try self.FormatRange(a, DecVal.FromF64(start), DecVal.FromF64(end))
}

/// Convenience: `formatRangeToParts` on `f64` values.
export NumberFormat.FormatF64RangeToParts(
    &self,
    a: &Arena into a,
    start: f64,
    end: f64,
): OutOfMemory![]NumberPart from a {
    return try self.FormatRangeToParts(a, DecVal.FromF64(start), DecVal.FromF64(end))
}
