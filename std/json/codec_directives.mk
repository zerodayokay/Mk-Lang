// Why: gen json.Codec and gen json.DomCodec read the same `/// json:`
// directives and refuse the same fields, so the two agree on every type's
// JSON shape.
//
// What: Supported and NoForm (which field types have a JSON form), the
// directive readers JsonFieldFlags, FieldJsonKey and VariantJsonKey, the
// checks ValidateJsonField and ValidateJsonVariant, JsonDefault (a skipped
// field's value), and the text helpers KeyText, Quoted, TagKey, OpenTagKey
// and JsonEscape.
//
// How: a directive is the `json:` line of a field's or a variant's doc
// comment (codegen.Directive), a comma-separated list of a quoted name and
// the words skip, optional and not_null. The generator reads it at each
// use, since the Gen API attaches nothing to a field.

import std.codegen

// FieldFlags is what a field's directive asks: skip (no JSON at all),
// omit_none (a none ?T is left out when writing) and not_null (a ?T is
// absent or a value, never null: none is left out when writing, and null is
// refused when reading).
struct FieldFlags {
    skip: bool
    omit_none: bool
    not_null: bool
}

// Directive is a parsed `json:` directive; ok is false for a malformed one,
// unknown true for one with a word it does not know.
struct Directive {
    has_key: bool
    key: str
    skip: bool
    omit_none: bool
    not_null: bool
    unknown: bool
    ok: bool
}

// Supported reports whether ty has a JSON form the codec writes.
Supported(ty: Type): bool {
    k := ty.Kind()
    if k == TypeKind.Scalar {
        return ty.Text() != "char" && ty.Text() != "void"
    }
    if k == TypeKind.Optional || k == TypeKind.Slice {
        return Supported(ty.Elem())
    }
    if IsList(ty) {
        return Supported(ElemOf(ty))
    }
    if IsDomValue(ty) {
        // json.DomValue has no codec: it is not plain (its Lists cannot be
        // copied out of the parsed tree), and std.json has no deep copy.
        return false
    }
    return k == TypeKind.Struct || k == TypeKind.Enum
}

// NoForm is the E0903 message for a field whose type has no JSON form.
NoForm(ty: Type): str {
    if HasDomValue(ty) {
        return "json.Codec: a json.DomValue field has no codec: a DomValue is not plain, so a codec cannot copy it out of the parsed tree; keep the DomValue itself, or give the field a codec type"
    }
    return "json.Codec: this field's type has no JSON form (str, bool, integers, f32, f64, ?T, []T, List[T], or a struct or enum with its own codec or Decode impl)"
}

// HasDomValue reports whether ty is json.DomValue or holds one through ?,
// [] or List.
HasDomValue(ty: Type): bool {
    k := ty.Kind()
    if k == TypeKind.Optional || k == TypeKind.Slice {
        return HasDomValue(ty.Elem())
    }
    if IsList(ty) {
        return HasDomValue(ElemOf(ty))
    }
    return IsDomValue(ty)
}

// IsDomValue reports whether ty is json.DomValue, by its name and its
// variants: a Type names no module, and only an interface answers Methods,
// so a user enum named DomValue is told apart by its shape.
IsDomValue(ty: Type): bool {
    if ty.Kind() != TypeKind.Enum || ty.Text() != "DomValue" {
        return false
    }
    vs := ty.Variants()
    if vs.Len() != 6 {
        return false
    }
    return vs[0].Name() == "Null" && vs[1].Name() == "Bool" && vs[2].Name() == "Number" && vs[3].Name() == "Text" && vs[4].Name() == "Array" && vs[5].Name() == "Object"
}

// IsList reports whether ty is the prelude List[U].
IsList(ty: Type): bool {
    return ty.Kind() == TypeKind.Struct && ty.Args().Len() == 1 && ty.Text() == "List"
}

// ElemOf is U of []U or List[U].
ElemOf(ty: Type): Type {
    if ty.Kind() == TypeKind.Slice {
        return ty.Elem()
    }
    return ty.Args()[0]
}

// KeyText is head followed by "name": in the run's arena. KeyText, Quoted
// and TagKey end in Must: a generator has no error path, and its arena
// failing ends the expansion, which no input of the program reaches.
KeyText(g: &Gen, head: str, name: str): str from g {
    esc := JsonEscape(g.Arena(), name)
    return g.Arena().Fmt("{head}\"{esc}\":", (head, esc)).Must()
}

// Quoted is "name" in the run's arena.
Quoted(g: &Gen, name: str): str from g {
    esc := JsonEscape(g.Arena(), name)
    return g.Arena().Fmt("\"{esc}\"", (esc)).Must()
}

// TagKey is {"variant":{"field": in the run's arena.
TagKey(g: &Gen, variant: str, field: str): str from g {
    a := g.Arena()
    ev := JsonEscape(a, variant)
    ef := JsonEscape(a, field)
    return a.Fmt("{{\"{ev}\":{{\"{ef}\":", (ev, ef)).Must()
}

// OpenTagKey is {"variant":{ in the run's arena.
OpenTagKey(g: &Gen, variant: str): str from g {
    a := g.Arena()
    ev := JsonEscape(a, variant)
    return a.Fmt("{{\"{ev}\":{{", (ev)).Must()
}

// JsonEscape is s as the inside of a JSON string: '"', '\' and the control
// characters escaped.
JsonEscape(a: &Arena, s: str): str from a, s {
    b := s.AsBytes()
    n := b.Len()
    var needs := false
    for i in 0..n {
        c := b[i]
        if c < 0x20 || c == 0x22 || c == 0x5C {
            needs = true
            break
        }
    }
    if !needs {
        return s
    }
    var t := Text.New(a)
    var run := 0
    for i in 0..n {
        c := b[i]
        if c < 0x20 || c == 0x22 || c == 0x5C {
            if run < i {
                t.Push(s[run..i]).Must()
            }
            if c == 0x22 {
                t.Push("\\\"").Must()
            } else if c == 0x5C {
                t.Push("\\\\").Must()
            } else if c == 0x0A {
                t.Push("\\n").Must()
            } else if c == 0x0D {
                t.Push("\\r").Must()
            } else if c == 0x09 {
                t.Push("\\t").Must()
            } else {
                t.Push(a.Fmt("\\u{c:04x}", (c)).Must()).Must()
            }
            run = i + 1
        }
    }
    if run < n {
        t.Push(s[run..n]).Must()
    }
    return a.Dup(t.Str()).Must()
}

// JsonFieldFlags is what f's directive asks (all false without one).
JsonFieldFlags(a: &Arena, f: Field): FieldFlags {
    match codegen.Directive(f.Doc(), "json") {
        some(dir) {
            parsed := ParseDirectiveTokens(a, dir)
            if parsed.ok {
                return FieldFlags(skip: parsed.skip, omit_none: parsed.omit_none || parsed.not_null, not_null: parsed.not_null)
            }
        }
        none {}
    }
    return FieldFlags(skip: false, omit_none: false, not_null: false)
}

// FieldJsonKey is f's JSON key: the directive's name, else f's own.
FieldJsonKey(a: &Arena, f: Field): str from a {
    match codegen.Directive(f.Doc(), "json") {
        some(dir) {
            parsed := ParseDirectiveTokens(a, dir)
            if parsed.ok && parsed.has_key {
                return parsed.key
            }
        }
        none {}
    }
    return a.Dup(f.Name()).Must()
}

// VariantJsonKey is v's JSON tag: the directive's name, else v's own.
VariantJsonKey(a: &Arena, v: Variant): str from a {
    match codegen.Directive(v.Doc(), "json") {
        some(dir) {
            parsed := ParseDirectiveTokens(a, dir)
            if parsed.ok && parsed.has_key {
                return parsed.key
            }
        }
        none {}
    }
    return a.Dup(v.Name()).Must()
}

// ValidateJsonField fails the run at f (E0903) when f cannot have a codec
// or its directive is malformed or contradicts its type.
ValidateJsonField(g: mut Gen, f: Field): bool {
    var skip := false
    var omit_none := false
    var not_null := false
    match codegen.Directive(f.Doc(), "json") {
        some(dir) {
            parsed := ParseDirectiveTokens(g.Arena(), dir)
            if !parsed.ok {
                g.FailAt(f, "json.Codec: invalid `json:` directive")
                return false
            }
            skip = parsed.skip
            omit_none = parsed.omit_none
            not_null = parsed.not_null
            if parsed.unknown {
                g.FailAt(f, "json.Codec: unknown `json:` directive option (expected a quoted name, `optional`, `not_null`, or `skip`)")
                return false
            }
        }
        none {}
    }
    if skip {
        if !JsonDefault(f.Type()).ok {
            g.FailAt(f, "json.Codec: `json: skip` requires an optional (?T) or scalar/`str` field")
            return false
        }
        return true
    }
    if !f.Exported() {
        g.FailAt(f, "json.Codec: a codec builds T from its exported fields, so every field must be exported")
        return false
    }
    if !Supported(f.Type()) {
        g.FailAt(f, NoForm(f.Type()))
        return false
    }
    if omit_none && f.Type().Kind() != TypeKind.Optional {
        g.FailAt(f, "json.Codec: `json: optional` requires an optional (?T) field")
        return false
    }
    if not_null && f.Type().Kind() != TypeKind.Optional {
        g.FailAt(f, "json.Codec: `json: not_null` requires an optional (?T) field")
        return false
    }
    return true
}

// ValidateJsonVariant fails the run when v's directive is anything but a
// quoted name.
ValidateJsonVariant(g: mut Gen, v: Variant): bool {
    match codegen.Directive(v.Doc(), "json") {
        some(dir) {
            parsed := ParseDirectiveTokens(g.Arena(), dir)
            if !parsed.ok || parsed.skip || parsed.omit_none || parsed.not_null || parsed.unknown || !parsed.has_key {
                g.Fail("json.Codec: variant `json:` directive only supports a quoted name")
                return false
            }
        }
        none {}
    }
    return true
}

// BadDirective is the parse of a malformed directive.
BadDirective(): Directive {
    return Directive(has_key: false, key: "", skip: false, omit_none: false, not_null: false, unknown: false, ok: false)
}

// ParseDirectiveTokens reads a `json:` directive's comma-separated tokens:
// at most one quoted name (with \" \\ \n \r \t escapes) and the words skip,
// optional and not_null.
ParseDirectiveTokens(a: &Arena, dir: str): Directive from a {
    b := dir.AsBytes()
    n := b.Len()
    var i := 0
    var has_key := false
    var key := ""
    var skip := false
    var omit_none := false
    var not_null := false
    for i < n {
        for i < n && (b[i] == 0x20 || b[i] == 0x09 || b[i] == 0x2C) {
            i += 1
        }
        if i >= n {
            break
        }
        if b[i] == 0x22 {
            i += 1
            var t := Text.New(a)
            var closed := false
            var run := i
            for i < n {
                c := b[i]
                if c == 0x22 {
                    if run < i {
                        t.Push(dir[run..i]).Must()
                    }
                    i += 1
                    closed = true
                    break
                }
                if c == 0x5C {
                    if run < i {
                        t.Push(dir[run..i]).Must()
                    }
                    i += 1
                    if i >= n {
                        return BadDirective()
                    }
                    esc := b[i]
                    i += 1
                    if esc == 0x22 {
                        t.Push("\"").Must()
                    } else if esc == 0x5C {
                        t.Push("\\").Must()
                    } else if esc == 0x6E {
                        t.Push("\n").Must()
                    } else if esc == 0x72 {
                        t.Push("\r").Must()
                    } else if esc == 0x74 {
                        t.Push("\t").Must()
                    } else {
                        return BadDirective()
                    }
                    run = i
                } else {
                    i += 1
                }
            }
            if !closed {
                return BadDirective()
            }
            val := a.Dup(t.Str()).Must()
            if val.Len() == 0 {
                return BadDirective()
            }
            has_key = true
            key = val
            for i < n && (b[i] == 0x20 || b[i] == 0x09) {
                i += 1
            }
            if i < n && b[i] != 0x2C {
                return BadDirective()
            }
        } else {
            start := i
            for i < n && b[i] != 0x2C {
                i += 1
            }
            tok := dir[start..i].Trim()
            if tok == "skip" {
                skip = true
            } else if tok == "optional" {
                omit_none = true
            } else if tok == "not_null" {
                not_null = true
            } else if tok.Len() > 0 {
                return Directive(has_key: false, key: "", skip: false, omit_none: false, not_null: false, unknown: true, ok: true)
            }
        }
    }
    return Directive(has_key: has_key, key: key, skip: skip, omit_none: omit_none, not_null: not_null, unknown: false, ok: true)
}

// JsonDefault is the value a skipped field of type ty takes, and whether
// ty has one.
JsonDefault(ty: Type): (code: Code, ok: bool) {
    k := ty.Kind()
    if k == TypeKind.Optional {
        return (code: quote { none }, ok: true)
    }
    if k == TypeKind.Scalar {
        s := ty.Text()
        if s == "bool" {
            return (code: quote { false }, ok: true)
        }
        if s == "str" {
            return (code: quote { "" }, ok: true)
        }
        if s == "f32" || s == "f64" {
            return (code: quote { 0.0 }, ok: true)
        }
        if s != "char" && s != "void" {
            return (code: quote { 0 }, ok: true)
        }
    }
    return (code: quote {}, ok: false)
}
