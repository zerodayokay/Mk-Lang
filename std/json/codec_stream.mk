// Why: gen json.Codec(T) reads T straight from the text, in one pass, with
// no DomValue: the emitted DecodeJson must fill typed locals from a
// Decoder, find repeated and missing keys, and hand nested values to their
// own DecodeJson.
//
// What: StreamDec, the reading of one value as a type; StreamFields, the
// reading of an object into a struct's or a variant's fields; and
// StreamEnum, the body of an enum's DecodeJson.
//
// How: a struct's DecodeJson declares one ?F local and one seen flag per
// field, opens the object with Decoder.BeginObject, and matches each key
// NextKey gives against the fields' JSON keys as a str match: a key with no
// escape is a slice of the text, so the match allocates nothing. A field's
// key seen again goes through Decoder.Repeated (DuplicateKey while
// duplicates are refused, else the value is read again and the last one
// wins); any other key goes to Decoder.SkipUnknown. After the object, a
// missing field that is not ?T is Mismatch at the object's '{'. A field of
// a struct or enum type is read by that type's DecodeJson, whether a codec
// wrote it or a person did (json.Decode), so the two compose.

// StreamDec reads the value at the decoder d as ty: after code, the local
// x holds it, or the method has failed. For ?U, x is the ?U: none for
// null, unless not_null, which leaves null to U's reader to refuse.
StreamDec(g: mut Gen, ty: Type, not_null: bool): (code: Code, x: Code) {
    x := g.Fresh("x")
    k := ty.Kind()
    if k == TypeKind.Scalar {
        s := ty.Text()
        if s == "str" {
            return (code: quote {
                $x := try d.ReadStr(a)
            }, x: x)
        }
        if s == "bool" {
            return (code: quote {
                $x := try d.ReadBool()
            }, x: x)
        }
        if s == "f64" {
            return (code: quote {
                $x := try d.ReadF64()
            }, x: x)
        }
        if s == "f32" {
            return (code: quote {
                $x := try d.ReadF32()
            }, x: x)
        }
        um := UnsignedMax(s)
        if um.ok {
            return (code: quote {
                $x := Cast[$(ty.Name())](try d.ReadUintRange($(um.hi)))
            }, x: x)
        }
        r := SignedRange(s)
        if r.ok {
            return (code: quote {
                $x := Cast[$(ty.Name())](try d.ReadIntRange($(r.lo), $(r.hi)))
            }, x: x)
        }
        if s == "i64" {
            return (code: quote {
                $x := try d.ReadI64()
            }, x: x)
        }
        return (code: quote {
            $x := Cast[$(ty.Name())](try d.ReadI64())
        }, x: x)
    }
    if k == TypeKind.Optional {
        d := StreamDec(g, ty.Elem(), false)
        if not_null {
            return (code: quote {
                $(d.code)
                $x: $(ty.Name()) = some($(d.x))
            }, x: x)
        }
        null := g.Fresh("null")
        return (code: quote {
            var $x: $(ty.Name()) = none
            $null := try d.TryNull()
            if !$null {
                $(d.code)
                $x = some($(d.x))
            }
        }, x: x)
    }
    if k == TypeKind.Slice || IsList(ty) {
        l := g.Fresh("l")
        c := g.Fresh("c")
        more := g.Fresh("more")
        d := StreamDec(g, ElemOf(ty), false)
        var make := quote {
            var $l := $(ty.Name()).New(a)
        }
        var done := quote {
            $x := $l
        }
        if k == TypeKind.Slice {
            make = quote {
                var $l := List[$(ty.Elem().Name())].New(a)
            }
            m := g.Fresh("m")
            done = quote {
                $m := $l.Done()
                $x := $m[..]
            }
        }
        return (code: quote {
            $make
            var $c := try d.BeginArray()
            for {
                $more := try d.NextElem(mut $c)
                if !$more {
                    break
                }
                $(d.code)
                try $l.Push($(d.x))
            }
            $done
        }, x: x)
    }
    return (code: quote {
        $x := try $(ty.Name()).DecodeJson(a, d)
    }, x: x)
}

// StreamFields reads the object at d into the fields fs and returns
// make(field: value, ...): for a struct, T itself; for an enum variant,
// T.V. Skipped fields take their defaults; their keys, like any key no
// field declares, go to SkipUnknown.
StreamFields(g: mut Gen, fs: []Field, make: Code): Code {
    o := g.Fresh("o")
    key := g.Fresh("key")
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
        seen := g.Fresh("seen")
        d := StreamDec(g, ft, flags.not_null)
        decls.Add(quote {
            var $seen := false
        })
        if ft.Kind() == TypeKind.Optional {
            decls.Add(quote {
                var $x: $(ft.Name()) = none
            })
            arms.Add(quote {
                $(g.Str(FieldJsonKey(g.Arena(), f))) {
                    if $seen {
                        try d.Repeated(&$o)
                    }
                    $seen = true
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
                    if $seen {
                        try d.Repeated(&$o)
                    }
                    $seen = true
                    $(d.code)
                    $x = some($(d.x))
                }
            })
            v := g.Fresh(f.Name())
            checks.Add(quote {
                $v := $x else { fail json.Mismatch(offset: $o.Open()) }
            })
            args = args.Then(quote { $(f.Name()): $v })
        }
        active += 1
    }
    if active == 0 {
        return quote {
            var $o := try d.BeginObject(a)
            for {
                $key := try d.NextKey(a, mut $o) else {
                    break
                }
                try d.SkipUnknown(a, mut $o, $key)
            }
            return $make($args)
        }
    }
    return quote {
        $decls
        var $o := try d.BeginObject(a)
        for {
            $key := try d.NextKey(a, mut $o) else {
                break
            }
            match $key {
                $arms
                _ {
                    try d.SkipUnknown(a, mut $o, $key)
                }
            }
        }
        $checks
        return $make($args)
    }
}

// StreamEnum is the body of an enum's DecodeJson: a unit variant is its
// tag as a string, a variant with a payload an object of one member, its
// tag, whose value payloads[i] (the name of an emitted function that reads
// that variant's fields) reads. Anything else is Mismatch: an unknown tag
// at the tag, a second member at its key, another kind of value at its
// first byte.
StreamEnum(g: mut Gen, payload: Block, units: Block, any_unit: bool, any_payload: bool): Code {
    at := g.Fresh("at")
    kind := g.Fresh("kind")
    var arms := g.Block()
    if any_unit {
        s := g.Fresh("s")
        arms.Add(quote {
            .String {
                $s := try d.ReadStrBorrowed(a)
                match $s {
                    $units
                    _ {}
                }
                fail json.Mismatch(offset: $at)
            }
        })
    }
    if any_payload {
        o := g.Fresh("o")
        tag := g.Fresh("tag")
        v := g.Fresh("v")
        more := g.Fresh("more")
        arms.Add(quote {
            .Object {
                var $o := try d.BeginObject(a)
                $tag := try d.NextKey(a, mut $o) else {
                    fail json.Mismatch(offset: $at)
                }
                $v := match $tag {
                    $payload
                    _ {
                        fail json.Mismatch(offset: $o.Key())
                    }
                }
                $more := try d.NextKey(a, mut $o)
                if $more.IsNone() {
                    return $v
                }
                fail json.Mismatch(offset: $o.Key())
            }
        })
    }
    return quote {
        $kind := try d.Peek()
        $at := d.Offset()
        match $kind {
            $arms
            _ {}
        }
        fail d.Mismatched()
    }
}
