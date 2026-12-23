// Why: writing JSON encoders and decoders by hand for every struct is
// tedious and error-prone; `gen json.Codec(T)` writes them at compile time,
// and they read the text directly, with no DomValue tree in between.
//
// What: the generators Codec and DomCodec. Codec emits, for a struct or an
// enum T, `impl json.Json for T` (FormatJson, compact JSON), `impl
// json.Decode for T` (DecodeJson, T read from a Decoder in one pass), and
// T.ParseJson(a, text) and T.ParseJsonWith(a, text, opts), which read a
// whole text as one T. DomCodec emits T.FromDom(a, v), which reads T from a
// DomValue tree a program already holds.
//
// How: the generators walk T through the Gen API and emit quoted code that
// calls only std.json's public names (Decoder's readers, DecodeOptions,
// WriteStr, DomValue's variants and accessors, Mismatch and Error), so a
// codec adds no public helper to std.json. They write them as json.X,
// literal names in their quotes, which resolve to this module's exported
// items (a module names itself by the last segment of its path); they come
// out pinned, so the user's module needs no import named json. The reading
// code is codec_stream.mk's (Codec) and codec_values.mk's DomDec
// (DomCodec); both read every type alike, so a text reads to the same T, or
// fails the same way, both ways.
//
// Shapes:
// - a struct is an object of its exported fields, in declaration order, by
//   field name; reading ignores unknown keys (or refuses them, with
//   DecodeOptions), takes the last of duplicates (or refuses them), and
//   fails with Mismatch on a missing field that is not ?T;
// - ?T is the value or null; reading takes a missing key or null as none
//   (with `json: not_null`, null is Mismatch and none is not written);
// - str, bool, the integers (read exactly: a fraction, an exponent or a
//   value out of the type's range is Mismatch), f32 and f64 (a negative
//   zero is written as -0.0, so that a reader with an integer type keeps
//   its sign; a NaN or an infinity as null, which reading then refuses),
//   []T and List[T] as arrays, and any other struct or enum through its
//   own FormatJson and DecodeJson (or FromDom);
// - every field must be exported, since reading builds T from the JSON
//   alone; any other field, and a field of a type with no JSON form (char,
//   [N]T, references, json.DomValue itself), is E0903 at the field. A
//   struct or enum field whose type has no FormatJson or DecodeJson is
//   E0905 in the emitted code;
// - an enum is externally tagged, as serde's default: a variant with no
//   payload is the string "V", one with a payload {"V":{fields}}.

/// Codec writes, for the struct or enum t, `impl json.Json for T` (whose
/// FormatJson writes T as compact JSON), `impl json.Decode for T` (whose
/// DecodeJson reads T from a json.Decoder), `T.ParseJson(a, text)` and
/// `T.ParseJsonWith(a, text, opts)`. Use it as `gen json.Codec(T)`.
///
/// Reading takes one pass over the text and builds no DomValue: keys are
/// matched as slices of the text (decoded only when escaped), unknown
/// values are skipped without allocating under the default options, and
/// only the strings T keeps (and its Lists) are allocated, in a, so the
/// result borrows a alone and the text may end before it. A
/// struct is an object of its exported fields, in declaration order, keyed
/// by field name. Reading skips unknown keys, takes the last of duplicate
/// keys, and fails with Mismatch at the object's '{' on a missing field
/// that is not ?T; DecodeOptions can refuse unknown keys, duplicate keys,
/// too many keys and deep nesting instead. A ?T is the value or null, and a
/// missing key reads as none. str, bool, the integers (read exactly), f32,
/// f64, []T and List[T] have their JSON forms; a float's negative zero is
/// written as -0.0, and a NaN or an infinity as null, which reading then
/// refuses. A field of another struct or enum type uses that type's own
/// FormatJson and DecodeJson: its own gen line, or a json.Decode impl
/// written by hand for a shape no codec writes. An enum is tagged by
/// variant name: a variant with no payload is the string "V", one with a
/// payload {"V":{fields}}.
///
/// E0903 at a field that is not exported or whose type has no JSON form
/// (char, [N]T, references, json.DomValue), or at a malformed `/// json:`
/// directive. Runs at compile time; the emitted readers allocate in their
/// arena, FormatJson nothing.
export Codec(g: mut Gen, t: Type) {
    if t.Kind() == TypeKind.Struct {
        CodecStruct(g, t)
        return
    }
    if t.Kind() == TypeKind.Enum {
        CodecEnum(g, t)
        return
    }
    g.FailOn(t, "json.Codec: only a struct or an enum can have a codec")
}

/// DomCodec writes, for the struct or enum t, `T.FromDom(a, v)`, which
/// reads T from a json.DomValue tree, for a program that already holds one
/// (a document read with json.ParseDom, part of it typed). Use it as `gen
/// json.DomCodec(T)`, beside `gen json.Codec(T)`; a field of another struct
/// or enum type needs that type's FromDom too.
///
/// FromDom reads every type as DecodeJson does, so a text that ParseDom
/// accepts reads to the same T through FromDom as through T.ParseJson, or
/// fails the same way, with Mismatch at offset -1 (a DomValue keeps no
/// offsets). Duplicate members: the last one wins. E0903 as Codec. Runs at
/// compile time; the emitted FromDom copies every string it keeps into a,
/// so its result borrows a alone and the DomValue may end before it.
export DomCodec(g: mut Gen, t: Type) {
    if t.Kind() == TypeKind.Struct {
        DomCodecStruct(g, t)
        return
    }
    if t.Kind() == TypeKind.Enum {
        DomCodecEnum(g, t)
        return
    }
    g.FailOn(t, "json.DomCodec: only a struct or an enum can have a codec")
}

// ValidFields reports whether every field of fs can have a codec (each bad
// field is E0903).
ValidFields(g: mut Gen, fs: []Field): bool {
    for f in fs {
        if !ValidateJsonField(g, f) {
            return false
        }
    }
    return true
}

// ValidVariants reports whether every variant of vs, and each of its
// fields, can have a codec.
ValidVariants(g: mut Gen, vs: []Variant): bool {
    for v in vs {
        if !ValidateJsonVariant(g, v) {
            return false
        }
        if !ValidFields(g, v.Fields()) {
            return false
        }
    }
    return true
}

// CodecStruct: FormatJson writes {"f":v,...}; DecodeJson reads the keys
// into one ?F local per field in one pass, then builds T.
CodecStruct(g: mut Gen, t: Type) {
    fs := t.Fields()
    if !ValidFields(g, fs) {
        return
    }
    enc := StructEnc(g, fs)
    dec := StreamFields(g, fs, t.Name())
    EmitCodec(g, t, quote {
        FormatJson(&self, w: mut Writer): WriteError!void {
            $enc
        }
    }, dec)
}

// StructEnc is the body of a struct's FormatJson.
StructEnc(g: mut Gen, fs: []Field): Block {
    var enc := g.Block()
    var any_omit := false
    for f in fs {
        flags := JsonFieldFlags(g.Arena(), f)
        if !flags.skip && flags.omit_none {
            any_omit = true
        }
    }
    if !any_omit {
        var n := 0
        for f in fs {
            flags := JsonFieldFlags(g.Arena(), f)
            if flags.skip {
                continue
            }
            head := if n > 0 { "," } else { "{" }
            place := quote { (&self.$(f.Name())) }
            e := Enc(g, f.Type(), place)
            enc.Add(quote {
                try w.Str($(g.Str(KeyText(&g, head, FieldJsonKey(g.Arena(), f)))))
                $e
            })
            n += 1
        }
        close := if n == 0 { "{}" } else { "}" }
        enc.Add(quote {
            try w.Str($(g.Str(close)))
        })
        return enc
    }
    comma := g.Fresh("comma")
    enc.Add(quote {
        try w.Str("{")
        var $comma := false
    })
    for f in fs {
        flags := JsonFieldFlags(g.Arena(), f)
        if flags.skip {
            continue
        }
        if flags.omit_none {
            x := g.Fresh("x")
            inner := Enc(g, f.Type().Elem(), x)
            enc.Add(quote {
                match (&self.$(f.Name())) {
                    some($x) {
                        if $comma {
                            try w.Str(",")
                        }
                        $comma = true
                        try w.Str($(g.Str(KeyText(&g, "", FieldJsonKey(g.Arena(), f)))))
                        $inner
                    }
                    none {}
                }
            })
        } else {
            place := quote { (&self.$(f.Name())) }
            e := Enc(g, f.Type(), place)
            enc.Add(quote {
                if $comma {
                    try w.Str(",")
                }
                $comma = true
                try w.Str($(g.Str(KeyText(&g, "", FieldJsonKey(g.Arena(), f)))))
                $e
            })
        }
    }
    enc.Add(quote {
        try w.Str("}")
    })
    return enc
}

// EmitCodec emits T's impl of json.Json (whose method is fmt), its impl of
// json.Decode (whose DecodeJson body is dec), and ParseJson and
// ParseJsonWith, exported as T is.
EmitCodec(g: mut Gen, t: Type, fmt: Code, dec: Code) {
    pub := if t.Exported() { quote { export } } else { quote {} }
    g.Emit(quote {
        impl json.Json for $(t.Name()) {
            $fmt
        }

        impl json.Decode for $(t.Name()) {
            DecodeJson(a: &Arena, d: mut json.Decoder): json.Error!$(t.Name()) from a {
                $dec
            }
        }

        $pub $(t.Name()).ParseJson(a: &Arena, text: str): json.Error!$(t.Name()) from a {
            var d := json.Decoder.New(text)
            v := try $(t.Name()).DecodeJson(a, mut d)
            try d.End()
            return v
        }

        $pub $(t.Name()).ParseJsonWith(a: &Arena, text: str, opts: json.DecodeOptions): json.Error!$(t.Name()) from a {
            var d := json.Decoder.With(text, opts)
            v := try $(t.Name()).DecodeJson(a, mut d)
            try d.End()
            return v
        }
    })
}

// CodecEnum: one FormatJson match arm per variant; DecodeJson reads a
// unit variant's tag string, or a payload variant's one-member object
// through an emitted reader of that variant's fields.
CodecEnum(g: mut Gen, t: Type) {
    vs := t.Variants()
    if vs.Len() == 0 {
        g.FailOn(t, "json.Codec: an enum with no variants has no values to encode")
        return
    }
    if !ValidVariants(g, vs) {
        return
    }
    var arms := g.Block()
    var units := g.Block()
    var payload := g.Block()
    var any_unit := false
    var any_payload := false
    for v in vs {
        fs := v.Fields()
        arms.Add(VariantEnc(g, v))
        if fs.Len() == 0 {
            any_unit = true
            units.Add(quote {
                $(g.Str(VariantJsonKey(g.Arena(), v))) {
                    return $(t.Name()).$(v.Name())
                }
            })
            continue
        }
        any_payload = true
        reader := g.Fresh(v.Name())
        body := StreamFields(g, fs, quote { $(t.Name()).$(v.Name()) })
        g.Emit(quote {
            $(reader)(a: &Arena, d: mut json.Decoder): json.Error!$(t.Name()) from a {
                $body
            }
        })
        payload.Add(quote {
            $(g.Str(VariantJsonKey(g.Arena(), v))) {
                try $(reader)(a, d)
            }
        })
    }
    dec := StreamEnum(g, payload, units, any_unit, any_payload)
    EmitCodec(g, t, quote {
        FormatJson(&self, w: mut Writer): WriteError!void {
            match self {
                $arms
            }
        }
    }, dec)
}

// VariantEnc is the FormatJson match arm of the variant v.
VariantEnc(g: mut Gen, v: Variant): Code {
    fs := v.Fields()
    if fs.Len() == 0 {
        return quote {
            .$(v.Name()) {
                try w.Str($(g.Str(Quoted(&g, VariantJsonKey(g.Arena(), v)))))
            }
        }
    }
    var any_omit := false
    var active := 0
    for f in fs {
        flags := JsonFieldFlags(g.Arena(), f)
        if !flags.skip {
            active += 1
            if flags.omit_none {
                any_omit = true
            }
        }
    }
    var body := g.Block()
    var binds := quote {}
    if !any_omit {
        if active == 0 {
            for i in 0..fs.Len() {
                if i > 0 {
                    binds = binds.Then(quote { , })
                }
                binds = binds.Then(quote { $(fs[i].Name()): _ })
            }
            body.Add(quote {
                try w.Str($(g.Str(OpenTagKey(&g, VariantJsonKey(g.Arena(), v)))))
            })
        } else {
            var n := 0
            for i in 0..fs.Len() {
                f := fs[i]
                if i > 0 {
                    binds = binds.Then(quote { , })
                }
                flags := JsonFieldFlags(g.Arena(), f)
                if flags.skip {
                    binds = binds.Then(quote { $(f.Name()): _ })
                    continue
                }
                b := g.Fresh(f.Name())
                binds = binds.Then(quote { $(f.Name()): $b })
                e := Enc(g, f.Type(), b)
                if n == 0 {
                    body.Add(quote {
                        try w.Str($(g.Str(TagKey(&g, VariantJsonKey(g.Arena(), v), FieldJsonKey(g.Arena(), f)))))
                        $e
                    })
                } else {
                    body.Add(quote {
                        try w.Str($(g.Str(KeyText(&g, ",", FieldJsonKey(g.Arena(), f)))))
                        $e
                    })
                }
                n += 1
            }
        }
    } else {
        comma := g.Fresh("comma")
        body.Add(quote {
            try w.Str($(g.Str(OpenTagKey(&g, VariantJsonKey(g.Arena(), v)))))
            var $comma := false
        })
        for i in 0..fs.Len() {
            f := fs[i]
            if i > 0 {
                binds = binds.Then(quote { , })
            }
            flags := JsonFieldFlags(g.Arena(), f)
            if flags.skip {
                binds = binds.Then(quote { $(f.Name()): _ })
                continue
            }
            b := g.Fresh(f.Name())
            binds = binds.Then(quote { $(f.Name()): $b })
            if flags.omit_none {
                x := g.Fresh("x")
                inner := Enc(g, f.Type().Elem(), x)
                body.Add(quote {
                    match $b {
                        some($x) {
                            if $comma {
                                try w.Str(",")
                            }
                            $comma = true
                            try w.Str($(g.Str(KeyText(&g, "", FieldJsonKey(g.Arena(), f)))))
                            $inner
                        }
                        none {}
                    }
                })
            } else {
                e := Enc(g, f.Type(), b)
                body.Add(quote {
                    if $comma {
                        try w.Str(",")
                    }
                    $comma = true
                    try w.Str($(g.Str(KeyText(&g, "", FieldJsonKey(g.Arena(), f)))))
                    $e
                })
            }
        }
    }
    body.Add(quote {
        try w.Str("}}")
    })
    return quote {
        .$(v.Name())($binds) {
            $body
        }
    }
}

// DomCodecStruct: FromDom reads the members into one ?F local per field,
// then builds T.
DomCodecStruct(g: mut Gen, t: Type) {
    fs := t.Fields()
    if !ValidFields(g, fs) {
        return
    }
    dec := DomFields(g, fs, quote { v }, t.Name())
    pub := if t.Exported() { quote { export } } else { quote {} }
    g.Emit(quote {
        $pub $(t.Name()).FromDom(a: &Arena, v: &json.DomValue): json.Error!$(t.Name()) from a {
            $dec
        }
    })
}

// DomCodecEnum: FromDom matches a unit variant's tag string, or the one
// member of a payload variant's object.
DomCodecEnum(g: mut Gen, t: Type) {
    vs := t.Variants()
    if vs.Len() == 0 {
        g.FailOn(t, "json.DomCodec: an enum with no variants has no values to decode")
        return
    }
    if !ValidVariants(g, vs) {
        return
    }
    var units := g.Block()
    var tagged := g.Block()
    for v in vs {
        fs := v.Fields()
        if fs.Len() == 0 {
            units.Add(quote {
                $(g.Str(VariantJsonKey(g.Arena(), v))) {
                    return $(t.Name()).$(v.Name())
                }
            })
            continue
        }
        src := quote { (&p.value) }
        make := quote { $(t.Name()).$(v.Name()) }
        dec := DomFields(g, fs, src, make)
        tagged.Add(quote {
            $(g.Str(VariantJsonKey(g.Arena(), v))) {
                $dec
            }
        })
    }
    pub := if t.Exported() { quote { export } } else { quote {} }
    g.Emit(quote {
        $pub $(t.Name()).FromDom(a: &Arena, v: &json.DomValue): json.Error!$(t.Name()) from a {
            match v {
                .Text(s) {
                    match *s {
                        $units
                        _ {}
                    }
                }
                .Object(members) {
                    ms := members.Items()
                    if ms.Len() == 1 {
                        p := &ms[0]
                        match p.key {
                            $tagged
                            _ {}
                        }
                    }
                }
                _ {}
            }
            fail json.Mismatch(offset: -1)
        }
    })
}

// DomFields reads the object src (a &json.DomValue expression) into one
// local per field, then returns make(field: local, ...). With no active
// field the object's members are not read, so none is bound (an unused
// binding is E0208 in the emitted code).
DomFields(g: mut Gen, fs: []Field, src: Code, make: Code): Code {
    mems := g.Fresh("members")
    ms_val := g.Fresh("ms")
    k := g.Fresh("k")
    mv := quote { (&$ms_val[$k].value) }
    var decls := g.Block()
    var arms := g.Block()
    var checks := g.Block()
    var args := quote {}
    var active := 0
    for i in 0..fs.Len() {
        f := fs[i]
        flags := JsonFieldFlags(g.Arena(), f)
        ft := f.Type()
        if i > 0 {
            args = args.Then(quote { , })
        }
        if flags.skip {
            def := JsonDefault(ft).code
            args = args.Then(quote { $(f.Name()): $def })
            continue
        }
        x := g.Fresh(f.Name())
        d := DomDec(g, ft, mv, flags.not_null)
        if ft.Kind() == TypeKind.Optional {
            decls.Add(quote {
                var $x: $(ft.Name()) = none
            })
            arms.Add(quote {
                $(g.Str(FieldJsonKey(g.Arena(), f))) {
                    $(d.code)
                    $x = $(d.x)
                }
            })
            args = args.Then(quote { $(f.Name()): $x })
        } else {
            decls.Add(quote {
                var $x: ?$(ft.Name()) = none
            })
            arms.Add(quote {
                $(g.Str(FieldJsonKey(g.Arena(), f))) {
                    $(d.code)
                    $x = some($(d.x))
                }
            })
            v := g.Fresh(f.Name())
            checks.Add(quote {
                $v := $x else fail json.Mismatch(offset: -1)
            })
            args = args.Then(quote { $(f.Name()): $v })
        }
        active += 1
    }
    if active == 0 {
        return quote {
            match $src {
                .Object(..) {}
                _ {
                    fail json.Mismatch(offset: -1)
                }
            }
            return $make($args)
        }
    }
    return quote {
        $decls
        match $src {
            .Object(members: $mems) {
                $ms_val := $mems.Items()
                for $k in 0..$ms_val.Len() {
                    match $ms_val[$k].key {
                        $arms
                        _ {}
                    }
                }
            }
            _ {
                fail json.Mismatch(offset: -1)
            }
        }
        $checks
        return $make($args)
    }
}
