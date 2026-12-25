// Why: extreme coefficients, negative ties and differing scales exercise
// the places where unchecked decimal arithmetic loses a digit or overflows.
// What: tests of parsing, formatting, rescaling, arithmetic and map keys.
// How: use exact text, both ends of i64 and equivalent spellings.

const Smallest: i64 = -9_223_372_036_854_775_807 - 1
const Largest: i64 = 9_223_372_036_854_775_807

// These literals and their sum fit at compile time and at run time.
const Total = Parse("1.25").Must().Add(Parse("-0.005").Must()).Must()

test "decimal parse and format preserve the scale even at both endpoints" (sys: &System) {
    cases: [7]str = [
        "0",
        "0.000000000000000000",
        "-0.000000000000000001",
        "-9223372036854775808",
        "9223372036854775807",
        "-9.223372036854775808",
        "922337203685477.5807",
    ]
    for s in cases {
        d := try Parse(s)
        var buf: [21]u8 = [b'x'; 21]
        Assert(d.FormatInto(mut buf) == s)
        Assert(try sys.arena.Fmt("{d}", (d)) == s)
        for i in 0..(21 - s.Len()) {
            Assert(buf[i] == b'x')
        }
    }
    Assert((try Parse("-9223372036854775808")).Coefficient() == Smallest)
    Assert((try Parse("+009223372036854775807")).Coefficient() == Largest)
    Assert(Total.Coefficient() == 1245 && Total.Scale() == 3)
}

SyntaxAt(s: str, offset: int) {
    _ = Parse(s) else e {
        match e {
            Syntax(offset: at) { Assert(at == offset) }
            _ { Assert(false) }
        }
        return
    }
    Assert(false)
}

test "decimal syntax reports the first invalid byte or missing digit" {
    SyntaxAt("", 0)
    SyntaxAt("-", 1)
    SyntaxAt("+.", 1)
    SyntaxAt(".5", 0)
    SyntaxAt("1.", 2)
    SyntaxAt("1.2.3", 3)
    SyntaxAt("1e2", 1)
    SyntaxAt(" 3", 0)
    SyntaxAt("1_2", 1)
    SyntaxAt("7.2 ", 3)
    SyntaxAt("1.２", 2)
    SyntaxAt("NaN", 0)
}

test "decimal rejects an invalid scale before arithmetic" {
    for n in [-1, 19] {
        _ = New(0, n) else e {
            Assert(e.scale == n)
            continue
        }
        Assert(false)
    }
    _ = Parse("0.0000000000000000000") else e {
        match e {
            InvalidScale(scale) { Assert(scale == 19) }
            _ { Assert(false) }
        }
        return
    }
    Assert(false)
}

test "decimal parsing checks the signed coefficient including fractional zeros" {
    for s in ["9223372036854775808", "-9223372036854775809", "9223372036854775807.0"] {
        _ = Parse(s) else e {
            match e {
                Overflow { continue }
                _ { Assert(false) }
            }
        }
        Assert(false)
    }
}

test "decimal rounding treats negative halves symmetrically and reports inexact" {
    d := try Parse("-1.245")
    Assert((try d.Rescale(2, Rounding.HalfEven)).Coefficient() == -124)
    Assert((try d.Rescale(2, Rounding.HalfAway)).Coefficient() == -125)
    Assert((try d.Rescale(1, Rounding.TowardZero)).Coefficient() == -12)
    Assert((try d.Rescale(4, Rounding.Exact)).Coefficient() == -12450)
    _ = d.Rescale(2, Rounding.Exact) else e {
        match e {
            Inexact { return }
            _ { Assert(false) }
        }
    }
    Assert(false)
}

test "decimal cancellation can bring the aligned result just into range" {
    x := try Parse("922337203685477581")
    y := try Parse("-0.3")
    Assert((try x.Add(y)).Coefficient() == Largest)
    Assert((try y.Add(x)).Coefficient() == Largest)
    z := try Parse("0.2")
    Assert((try z.Sub(x)).Coefficient() == Smallest)
    Assert(y.Less(&x) && x.Cmp(y) == 1 && y.Cmp(x) == -1)
    _ = x.Sub(z) else return
    Assert(false)
}

test "decimal equivalent scales find the same map key and keep the original spelling" (sys: &System) {
    var m := Map[Decimal, int].New(sys.arena)
    a := try Parse("+01.0")
    b := try Parse("1.00")
    z := try Parse("-0.00")
    zero_value := Zero[Decimal]()
    Assert(a.Eq(&b) && !a.Less(&b) && !b.Less(&a))
    Assert(z.Eq(&zero_value))
    try {
        m.Set(a, 1)
        m.Set(b, 2)
        m.Set(z, 3)
    }
    Assert(m.Len() == 2 && *m.Get(&a).Must() == 2 && *m.Get(&zero_value).Must() == 3)
    Assert(try sys.arena.Fmt("{a} {b} {z}", (a, b, z)) == "1.0 1.00 0.00")
}
