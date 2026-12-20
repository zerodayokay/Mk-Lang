// Why: decimal displays must preserve significant digits, even when the
// coefficient is wider than a machine integer or a locale needs many groups.
//
// What: precision, scale, increments, priority and grouping regressions.
//
// How: compare literal results, hand-built coefficients, and independently
// constructed groups on both baked data profiles.

import blob
import locale

test "DecVal boundary rounds a 791-digit carry in directed and nearest modes" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    var t := Text.New(&a)
    try t.Push("0.")
    for _ in 0..791 {
        try t.Push("9")
    }
    try t.Push("1")
    n := t.Done()
    Assert(try RoundedFrac(&a, n, 791, 1, RoundingMode.Ceil) == "1")
    Assert(try RoundedFrac(&a, n, 791, 1, RoundingMode.HalfExpand) == n[0..793])
}

test "DecVal boundary preserves a caller's full coefficient" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    var d := DecVal(len: 800, dec_pos: 800, ..zero)
    d.digits[0] = 2
    d.digits[791] = 4
    d.digits[799] = 7
    full := try ZeroRun(&a, "2", 790, "400000007")
    Assert(try d.RawDecimalStr(&a, 1) == full)
    Assert(try d.RoundFrac(0, 0, 1, RoundingMode.Trunc).RawDecimalStr(&a, 1) == full)
    Assert(try DecVal.FromStr(full).RawDecimalStr(&a, 1) == full)
}

test "DecVal boundary admits small exponent shifts on long mantissas" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    high := DecVal.FromStr(try ZeroRun(&a, "1", 20_000, "e1"))
    low := DecVal.FromStr(try ZeroRun(&a, "-0.", 20_000, "1e-1"))
    Assert(high.kind == DecKind.Finite && high.dec_pos == 20_002)
    Assert(low.neg && !low.IsZero() && low.dec_pos == -20_001)
    Assert(DecVal.FromStr(try ZeroRun(&a, "1", 20_000, "e100000000")).kind == DecKind.Infinity)
}

test "DecVal boundary rounds increments after 18 digits with ties and carries" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    Assert(try RoundedFrac(
        &a,
        "1234567890123456789.125",
        2,
        25,
        RoundingMode.HalfEven,
    ) == "1234567890123456789")
    Assert(try RoundedFrac(
        &a,
        "1234567890123456789.375",
        2,
        25,
        RoundingMode.HalfEven,
    ) == "1234567890123456789.5")
    Assert(try RoundedFrac(
        &a,
        "-9999999999999999999.975",
        2,
        5,
        RoundingMode.Floor,
    ) == "10000000000000000000")
    Assert(try RoundedFrac(
        &a,
        "-10000000000000000003",
        0,
        5,
        RoundingMode.Ceil,
    ) == "10000000000000000000")
    Assert(try RoundedFrac(
        &a,
        "99999999999999997500",
        0,
        5000,
        RoundingMode.HalfEven,
    ) == "100000000000000000000")
}

test "DecVal boundary compares rounding magnitudes before display padding" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    large := DecVal.FromStr("12345").ApplyRounding(true, 0, 0, true, 1, 2, 1,
        RoundingMode.HalfExpand, RoundingPriority.LessPrecision, TrailingZeroDisplay.Auto)
    Assert(try large.RawDecimalStr(&a, 1) == "12000")
    one := DecVal.FromI64(1).ApplyRounding(true, 0, 1, true, 2, 2, 1,
        RoundingMode.HalfExpand, RoundingPriority.MorePrecision, TrailingZeroDisplay.Auto)
    Assert(try one.RawDecimalStr(&a, 1) == "1.0")
    zero := DecVal.FromI64(0).ApplyRounding(true, 0, 1, true, 2, 2, 1,
        RoundingMode.HalfExpand, RoundingPriority.LessPrecision, TrailingZeroDisplay.Auto)
    Assert(try zero.RawDecimalStr(&a, 1) == "0")
}

CheckGroups(
    a: &Arena,
    p: &blob.Provider,
    lang: str,
    width: int,
): locale.InvalidLocale|OutOfMemory!void {
    req: [1]str = [lang]
    loc := try locale.LookupMatcher(a, p, &req, "en")
    fmt := NumberFormat.New(p, &loc, NumberOptions.Default())
    digits := try ZeroRun(a, "1", width * 100 + 3, "")
    var t := Text.New(a)
    try t.Push("1")
    for _ in 0..100 {
        try t.Push(if width == 3 { ",000" } else { ",00" })
    }
    try t.Push(",000")
    val := DecVal.FromStr(digits)
    Assert(try fmt.FormatDecimal(a, val) == t.Done())
    parts := try fmt.FormatToParts(a, val)
    Assert(parts.Len() == 203)
    for i in 0..101 {
        Assert(parts[2 * i + 1].kind == PartKind.Group)
    }
}

test "DecVal boundary handles over 64 separators in full and minimal data" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    full := blob.BakedFull()
    mini := blob.BakedMinimal()
    try CheckGroups(&a, &full, "en-US", 3)
    try CheckGroups(&a, &mini, "en-US", 3)
    try CheckGroups(&a, &full, "hi-IN", 2)
}

test "DecVal ParseExact distinguishes range and syntax from display conversion" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    for invalid in [
        "",
        " -3",
        "2 ",
        "1e+",
        "2e",
        ".",
        "+",
        "4.2.1",
        "--0",
        "NaN",
        "Infinity",
        "1x",
    ] {
        _ = DecVal.ParseExact(invalid) else e {
            Assert(match e { InvalidDecimal { true }
                DecimalRange { false } })
            continue
        }
        Assert(false)
    }
    over := try ZeroRun(&a, "1", 799, "1")
    for large in ["1e10001", "-1e-10001", over] {
        _ = DecVal.ParseExact(large) else e {
            Assert(match e { DecimalRange { true }
                InvalidDecimal { false } })
            continue
        }
        Assert(false)
    }
    full := try ZeroRun(&a, "2", 798, "70")
    Assert((try DecVal.ParseExact(full)).len == 800)
    Assert((try DecVal.ParseExact("-0e99999999999999999999")).neg)
    Assert((try DecVal.ParseExact("-.05E+2")).dec_pos == 1)
    Assert((try DecVal.ParseExact("+1.")).len == 1)
    Assert(DecVal.FromStr("1e400").kind == DecKind.Finite)
    Assert(DecVal.FromStr(" 2.0x").dec_pos == 1)
}

test "DecVal boundary at the last rounding guard keeps tie direction" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    tie := try ZeroRun(&a, "0.1", 798, "5")
    above := try ZeroRun(&a, tie, 200, "1")
    below := try ZeroRun(&a, "0.1", 798, "499")
    want := try ZeroRun(&a, "0.1", 797, "1")
    Assert(try RoundedFrac(&a, tie, 799, 1, RoundingMode.HalfEven) == "0.1")
    Assert(try RoundedFrac(&a, above, 799, 1, RoundingMode.HalfEven) == want)
    Assert(try RoundedFrac(&a, below, 799, 1, RoundingMode.HalfExpand) == "0.1")
    var d := DecVal.FromStr(above)
    d.TrimTrailing()
    Assert(try d.RoundSig(1, 799, RoundingMode.HalfTrunc).RawDecimalStr(&a, 1) == want)
    zero_guard := try ZeroRun(&a, "0.1", 801, "1")
    Assert(try RoundedFrac(&a, zero_guard, 799, 1, RoundingMode.Expand) == want)
}

test "DecVal boundary preserves small legacy increments with implicit zeros" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    Assert(try RoundedFrac(&a, "10000", 0, 3, RoundingMode.Trunc) == "9999")
    Assert(try RoundedFrac(&a, "10000", 0, 3, RoundingMode.Expand) == "10002")
}

test "DecVal boundary handles odd and even multiples of two thousand" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    even := try RoundedFrac(&a, "10000000000000001000", 0, 2000, RoundingMode.HalfEven)
    odd := try RoundedFrac(&a, "10000000000000011000", 0, 2000, RoundingMode.HalfEven)
    Assert(even == "10000000000000000000")
    Assert(odd == "10000000000000012000")
}

test "DecVal boundary keeps a half plus a digit beyond 800 zeros in all modes" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    modes: [9]RoundingMode = [
        RoundingMode.Ceil, RoundingMode.Floor, RoundingMode.Expand, RoundingMode.Trunc,
        RoundingMode.HalfCeil, RoundingMode.HalfFloor, RoundingMode.HalfExpand,
        RoundingMode.HalfTrunc, RoundingMode.HalfEven,
    ]
    pos := DecVal.FromStr(try ZeroRun(&a, "0.5", 800, "1"))
    neg := DecVal.FromStr(try ZeroRun(&a, "-0.5", 800, "1"))
    tie := DecVal.FromStr(try ZeroRun(&a, "0.5", 801, ""))
    for mode in modes {
        p := pos.RoundFrac(0, 0, 1, mode)
        n := neg.RoundFrac(0, 0, 1, mode)
        Assert(!p.neg && n.neg)
        down := mode == RoundingMode.Floor || mode == RoundingMode.Trunc
        up := mode == RoundingMode.Ceil || mode == RoundingMode.Trunc
        Assert(try p.RawDecimalStr(&a, 1) == if down { "0" } else { "1" })
        Assert(try n.RawDecimalStr(&a, 1) == if up { "0" } else { "1" })
        tie_up := mode == RoundingMode.Ceil || mode == RoundingMode.Expand ||
            mode == RoundingMode.HalfExpand || mode == RoundingMode.HalfCeil
        Assert(tie.RoundFrac(0, 0, 1, mode).IsZero() != tie_up)
    }
}

test "DecVal boundary checks integer precision on carry and exponent saturation" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    n := DecVal.FromStr("-9999")
    less := n.ApplyRounding(true, 0, 0, true, 1, 2, 1, RoundingMode.HalfEven,
        RoundingPriority.LessPrecision, TrailingZeroDisplay.Auto)
    more := n.ApplyRounding(true, 0, 0, true, 1, 2, 1, RoundingMode.HalfEven,
        RoundingPriority.MorePrecision, TrailingZeroDisplay.Auto)
    Assert(less.neg && try less.RawDecimalStr(&a, 1) == "10000")
    Assert(more.neg && try more.RawDecimalStr(&a, 1) == "9999")
    top := DecVal.FromU64(18_446_744_073_709_551_615)
    Assert(try top.RawDecimalStr(&a, 1) == "18446744073709551615")
    for huge in [
        "1e99999999999999999999999999999999999",
        "-1e-99999999999999999999999999999999999",
    ] {
        v := DecVal.FromStr(huge)
        Assert(if v.neg { v.IsZero() } else { v.kind == DecKind.Infinity })
        _ = DecVal.ParseExact(huge) else e {
            Assert(match e {
                DecimalRange { true }
                InvalidDecimal { false }
            })
            continue
        }
        Assert(false)
    }
}
