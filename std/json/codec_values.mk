// Why: generated codecs need the same JSON representation for field
// values whether they belong to a struct or an enum variant, and the tree
// reader (gen json.DomCodec) must read exactly what the Decoder reads.
//
// What: Enc, the writing of one value, and DomDec, the reading of one
// value from a DomValue.
//
// How: recurse through optional and collection types, emit scalar
// conversions directly, and delegate nested structs and enums to their
// own FormatJson and FromDom. DomDec reads each type as the Decoder's
// reader for it does (Decoder.ReadIntRange, ReadUintRange, ReadF32, ...):
// an unsigned integer is decimal digits alone, a signed one an integer
// that fits, an f32 the text's nearest f32 (DomValue.F32), so a text reads
// to the same value or the same refusal both ways.

// Enc writes the value that e (a &ty expression) refers to; w is the
// emitted method's writer.
Enc(g: mut Gen, ty: Type, e: Code): Code {
    k := ty.Kind()
    if k == TypeKind.Scalar {
        s := ty.Text()
        if s == "str" {
            return quote {
                try json.WriteStr(w, *$e)
            }
        }
        if s == "bool" {
            return quote {
                try w.Str(if *$e { "true" } else { "false" })
            }
        }
        if s == "f32" || s == "f64" {
            // NaN - NaN and inf - inf are NaN; JSON has neither. Format
            // writes a negative zero, the one value with a bit set that
            // equals 0.0, as -0, and a reader that takes a number with no
            // fraction for an integer would lose its sign.
            return quote {
                if *$e - *$e != 0.0 {
                    try w.Str("null")
                } else if *$e == 0.0 && $e.Bits() != 0 {
                    try w.Str("-0.0")
                } else {
                    try $e.Format(w)
                }
            }
        }
        return quote {
            try $e.Format(w)
        }
    }
    if k == TypeKind.Optional {
        x := g.Fresh("x")
        inner := Enc(g, ty.Elem(), x)
        return quote {
            match $e {
                some($x) {
                    $inner
                }
                none {
                    try w.Str("null")
                }
            }
        }
    }
    if k == TypeKind.Slice || IsList(ty) {
        xs := g.Fresh("xs")
        i := g.Fresh("i")
        item := quote { (&$xs[$i]) }
        inner := Enc(g, ElemOf(ty), item)
        seq := if k == TypeKind.Slice { quote { *$e } } else { quote { $e.Items() } }
        return quote {
            $xs := $seq
            try w.Str("[")
            for $i in 0..$xs.Len() {
                if $i > 0 {
                    try w.Str(",")
                }
                $inner
            }
            try w.Str("]")
        }
    }
    return quote {
        try $e.FormatJson(w)
    }
}

// UnsignedMax is the largest value of the unsigned scalar s; ok is false
// for a type that is not unsigned.
UnsignedMax(s: str): (hi: u64, ok: bool) {
    if s == "u8" {
        return (hi: 255, ok: true)
    }
    if s == "u16" {
        return (hi: 65535, ok: true)
    }
    if s == "u32" {
        return (hi: 4294967295, ok: true)
    }
    if s == "u64" || s == "uint" {
        return (hi: 18446744073709551615, ok: true)
    }
    return (hi: 0, ok: false)
}

// SignedRange is the least and largest value of the signed scalar s; ok is
// false for i64 and int, which need no check.
SignedRange(s: str): (lo: i64, hi: i64, ok: bool) {
    if s == "i8" {
        return (lo: -128, hi: 127, ok: true)
    }
    if s == "i16" {
        return (lo: -32768, hi: 32767, ok: true)
    }
    if s == "i32" {
        return (lo: -2147483648, hi: 2147483647, ok: true)
    }
    return (lo: 0, hi: 0, ok: false)
}

// DomDec reads the value src (a &json.DomValue expression) as ty: after
// code, the local x holds it, or the method has failed with Mismatch (or
// OutOfMemory, or a nested FromDom's error). For ?U, x is the ?U; with
// not_null, null is Mismatch rather than none.
DomDec(g: mut Gen, ty: Type, src: Code, not_null: bool): (code: Code, x: Code) {
    x := g.Fresh("x")
    k := ty.Kind()
    if k == TypeKind.Scalar {
        s := ty.Text()
        if s == "str" {
            // A match, not DomValue.Str: the borrow checker refuses the
            // accessor's result pushed into a List in a loop. The text is
            // copied into a (Arena.Dup), so the value FromDom builds holds
            // no loan of the parsed tree, and FromDom is declared `from a`.
            return (code: quote {
                $x := match $src {
                    .Text(s) {
                        try a.Dup(*s)
                    }
                    _ {
                        fail json.Mismatch(offset: -1)
                    }
                }
            }, x)
        }
        if s == "bool" {
            return (code: quote {
                $x := match $src {
                    .Bool(b) {
                        *b
                    }
                    _ {
                        fail json.Mismatch(offset: -1)
                    }
                }
            }, x)
        }
        if s == "f64" {
            return (code: quote {
                $x := $src.Float() else fail json.Mismatch(offset: -1)
            }, x)
        }
        if s == "f32" {
            return (code: quote {
                $x := $src.F32() else fail json.Mismatch(offset: -1)
            }, x)
        }
        n := g.Fresh("n")
        um := UnsignedMax(s)
        if um.ok {
            // Decimal digits alone (no sign, fraction or exponent), at most
            // the type's largest value, as Decoder.ReadUintRange reads it
            // ("007", which only a Number made by hand can hold, is 7).
            t := g.Fresh("text")
            tb := g.Fresh("b")
            i := g.Fresh("i")
            d := g.Fresh("d")
            good := g.Fresh("good")
            limit := g.Fresh("limit")
            return (code: quote {
                var $n: u64 = 0
                var $good := false
                $limit: u64 = $(um.hi)
                match $src {
                    .Number(text: $t) {
                        $tb := $t.AsBytes()
                        $good = $tb.Len() > 0
                        for $i in 0..$tb.Len() {
                            if $tb[$i] < 0x30 || $tb[$i] > 0x39 {
                                $good = false
                                break
                            }
                            $d := u64($tb[$i] - 0x30)
                            if $n > ($limit - $d) / 10 {
                                $good = false
                                break
                            }
                            $n = $n * 10 + $d
                        }
                    }
                    _ {}
                }
                if !$good {
                    fail json.Mismatch(offset: -1)
                }
                $x := Cast[$(ty.Name())]($n)
            }, x)
        }
        r := SignedRange(s)
        check := if r.ok {
            quote { $n < $(r.lo) || $n > $(r.hi) }
        } else {
            quote { false }
        }
        return (code: quote {
            $n := $src.Int() else fail json.Mismatch(offset: -1)
            if $check {
                fail json.Mismatch(offset: -1)
            }
            $x := Cast[$(ty.Name())]($n)
        }, x)
    }
    if k == TypeKind.Optional {
        d := DomDec(g, ty.Elem(), src, false)
        if not_null {
            return (code: quote {
                $(d.code)
                $x: $(ty.Name()) = some($(d.x))
            }, x)
        }
        return (code: quote {
            $x: $(ty.Name()) = match $src {
                .Null { none }
                _ {
                    $(d.code)
                    some($(d.x))
                }
            }
        }, x)
    }
    if k == TypeKind.Slice || IsList(ty) {
        l := g.Fresh("l")
        arr := g.Fresh("arr")
        it := g.Fresh("items")
        i := g.Fresh("i")
        item := quote { (&$it[$i]) }
        d := DomDec(g, ElemOf(ty), item, false)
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
            match $src {
                .Array(items: $arr) {
                    $it := $arr.Items()
                    for $i in 0..$it.Len() {
                        $(d.code)
                        try $l.Push($(d.x))
                    }
                }
                _ {
                    fail json.Mismatch(offset: -1)
                }
            }
            $done
        }, x)
    }
    return (code: quote {
        $x := try $(ty.Name()).FromDom(a, $src)
    }, x)
}
