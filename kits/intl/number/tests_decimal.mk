// Why: DecVal must never panic on extreme inputs and must round exactly: a
// nonzero digit far past the stored digits still decides a tie, and a short
// string must not expand to an unbounded number of digits.
//
// What: unit tests for DecVal.FromI64 extrema, the FromStr sticky tail past
// 790 significant digits across all rounding modes, increments and
// significant digits, the 790-digit boundary, exponent saturation and the
// MaxDecExp bound, and truncation of the sticky digit.
//
// How: parses long strings built in an Arena, rounds them and compares
// RawDecimalStr output; extreme exponents are checked by kind and fields.

test "DecVal.FromI64 handles negative values and i64 extrema without panic" (sys: &System) {
    var ar := try Arena.New(sys.heap)
    defer ar.Free()

    min_i64: i64 = -9_223_372_036_854_775_807 - 1
    max_i64: i64 = 9_223_372_036_854_775_807

    d0 := DecVal.FromI64(0)
    Assert(d0.kind == DecKind.Finite && !d0.neg)
    Assert(try d0.RawDecimalStr(&ar, 1) == "0")

    d1 := DecVal.FromI64(1)
    Assert(d1.kind == DecKind.Finite && !d1.neg)
    Assert(try d1.RawDecimalStr(&ar, 1) == "1")

    dm1 := DecVal.FromI64(-1)
    Assert(dm1.kind == DecKind.Finite && dm1.neg)
    Assert(try dm1.RawDecimalStr(&ar, 1) == "1")

    dm42 := DecVal.FromI64(-4200)
    Assert(dm42.kind == DecKind.Finite && dm42.neg)
    Assert(try dm42.RawDecimalStr(&ar, 1) == "4200")

    dmax := DecVal.FromI64(max_i64)
    Assert(dmax.kind == DecKind.Finite && !dmax.neg)
    Assert(try dmax.RawDecimalStr(&ar, 1) == "9223372036854775807")

    dmin1 := DecVal.FromI64(min_i64 + 1)
    Assert(dmin1.kind == DecKind.Finite && dmin1.neg)
    Assert(try dmin1.RawDecimalStr(&ar, 1) == "9223372036854775807")

    dmin := DecVal.FromI64(min_i64)
    Assert(dmin.kind == DecKind.Finite && dmin.neg)
    Assert(try dmin.RawDecimalStr(&ar, 1) == "9223372036854775808")
}

// Builds `prefix` followed by `zeros` ASCII zeros and then `suffix`.
ZeroRun(a: &Arena, prefix: str, zeros: int, suffix: str): OutOfMemory!str from a {
    var t := Text.New(a)
    try t.Push(prefix)
    for _ in 0..zeros {
        try t.Push("0")
    }
    try t.Push(suffix)
    return t.Done()
}

// Parses `s`, rounds it to `max_frac` fraction digits with increment `inc`
// under `mode`, and returns the unsigned digits.
RoundedFrac(
    a: &Arena,
    s: str,
    max_frac: int,
    inc: int,
    mode: RoundingMode,
): OutOfMemory!str from a {
    r := DecVal.FromStr(s).RoundFrac(0, max_frac, inc, mode)
    return try r.RawDecimalStr(a, 1)
}

test "DecVal.FromStr keeps a nonzero digit past 790 significant digits for rounding" (sys: &System) {
    var ar := try Arena.New(sys.heap)
    defer ar.Free()

    // 0.5 followed by 800 zeros and a 1: strictly above the half-way point.
    above := try ZeroRun(&ar, "0.5", 800, "1")
    Assert(try RoundedFrac(&ar, above, 0, 1, RoundingMode.HalfEven) == "1")
    Assert(try RoundedFrac(&ar, above, 0, 1, RoundingMode.HalfTrunc) == "1")
    Assert(try RoundedFrac(&ar, above, 0, 1, RoundingMode.HalfFloor) == "1")
    Assert(try RoundedFrac(&ar, above, 0, 1, RoundingMode.HalfCeil) == "1")
    Assert(try RoundedFrac(&ar, above, 0, 1, RoundingMode.HalfExpand) == "1")
    Assert(try RoundedFrac(&ar, above, 0, 1, RoundingMode.Ceil) == "1")
    Assert(try RoundedFrac(&ar, above, 0, 1, RoundingMode.Expand) == "1")
    Assert(try RoundedFrac(&ar, above, 0, 1, RoundingMode.Floor) == "0")
    Assert(try RoundedFrac(&ar, above, 0, 1, RoundingMode.Trunc) == "0")

    neg_above := try ZeroRun(&ar, "-0.5", 800, "1")
    Assert(DecVal.FromStr(neg_above).neg)
    Assert(try RoundedFrac(&ar, neg_above, 0, 1, RoundingMode.HalfEven) == "1")
    Assert(try RoundedFrac(&ar, neg_above, 0, 1, RoundingMode.HalfTrunc) == "1")
    Assert(try RoundedFrac(&ar, neg_above, 0, 1, RoundingMode.HalfFloor) == "1")
    Assert(try RoundedFrac(&ar, neg_above, 0, 1, RoundingMode.HalfCeil) == "1")
    Assert(try RoundedFrac(&ar, neg_above, 0, 1, RoundingMode.Ceil) == "0")
    Assert(try RoundedFrac(&ar, neg_above, 0, 1, RoundingMode.Expand) == "1")
    Assert(try RoundedFrac(&ar, neg_above, 0, 1, RoundingMode.Floor) == "1")
    Assert(try RoundedFrac(&ar, neg_above, 0, 1, RoundingMode.Trunc) == "0")

    // Only zeros past the stored digits: still an exact tie.
    tie := try ZeroRun(&ar, "0.5", 801, "")
    Assert(try RoundedFrac(&ar, tie, 0, 1, RoundingMode.HalfEven) == "0")
    Assert(try RoundedFrac(&ar, tie, 0, 1, RoundingMode.HalfTrunc) == "0")
    Assert(try RoundedFrac(&ar, tie, 0, 1, RoundingMode.HalfFloor) == "0")
    Assert(try RoundedFrac(&ar, tie, 0, 1, RoundingMode.HalfExpand) == "1")
    Assert(try RoundedFrac(&ar, tie, 0, 1, RoundingMode.HalfCeil) == "1")

    // An integer whose only fractional digit lies past the stored digits.
    one := try ZeroRun(&ar, "1.0", 800, "1")
    Assert(try RoundedFrac(&ar, one, 0, 1, RoundingMode.Ceil) == "2")
    Assert(try RoundedFrac(&ar, one, 0, 1, RoundingMode.Expand) == "2")
    Assert(try RoundedFrac(&ar, one, 0, 1, RoundingMode.Floor) == "1")
    Assert(try RoundedFrac(&ar, one, 0, 1, RoundingMode.Trunc) == "1")
    Assert(try RoundedFrac(&ar, one, 0, 1, RoundingMode.HalfEven) == "1")
    neg_one := try ZeroRun(&ar, "-1.0", 800, "1")
    Assert(try RoundedFrac(&ar, neg_one, 0, 1, RoundingMode.Floor) == "2")
    Assert(try RoundedFrac(&ar, neg_one, 0, 1, RoundingMode.Ceil) == "1")

    // Significant-digit rounding sees the same tail.
    sig := DecVal.FromStr(try ZeroRun(&ar, "2.5", 800, "1")).RoundSig(1, 1, RoundingMode.HalfEven)
    Assert(try sig.RawDecimalStr(&ar, 1) == "3")
    sig_tie := DecVal.FromStr(try ZeroRun(&ar, "2.5", 801, "")).RoundSig(
        1,
        1,
        RoundingMode.HalfEven,
    )
    Assert(try sig_tie.RawDecimalStr(&ar, 1) == "2")
}

test "DecVal.FromStr keeps a nonzero tail past 790 digits for rounding increments" (sys: &System) {
    var ar := try Arena.New(sys.heap)
    defer ar.Free()

    above := try ZeroRun(&ar, "2.5", 800, "1")
    Assert(try RoundedFrac(&ar, above, 0, 5, RoundingMode.HalfEven) == "5")
    Assert(try RoundedFrac(&ar, above, 0, 5, RoundingMode.HalfTrunc) == "5")
    tie := try ZeroRun(&ar, "2.5", 801, "")
    Assert(try RoundedFrac(&ar, tie, 0, 5, RoundingMode.HalfEven) == "0")
    Assert(try RoundedFrac(&ar, tie, 0, 5, RoundingMode.HalfTrunc) == "0")

    five := try ZeroRun(&ar, "5.0", 800, "1")
    Assert(try RoundedFrac(&ar, five, 0, 5, RoundingMode.Ceil) == "10")
    Assert(try RoundedFrac(&ar, five, 0, 5, RoundingMode.Floor) == "5")

    q := try ZeroRun(&ar, "0.125", 800, "1")
    Assert(try RoundedFrac(&ar, q, 2, 25, RoundingMode.HalfEven) == "0.25")
    q_tie := try ZeroRun(&ar, "0.125", 801, "")
    Assert(try RoundedFrac(&ar, q_tie, 2, 25, RoundingMode.HalfEven) == "0")
}

test "DecVal.FromStr rounds exactly when keeping 790 significant digits" (sys: &System) {
    var ar := try Arena.New(sys.heap)
    defer ar.Free()

    // Digit 790 is a 5; a nonzero digit follows ten places later.
    above := try ZeroRun(&ar, "0.1", 789, try ZeroRun(&ar, "5", 10, "1"))
    tie := try ZeroRun(&ar, "0.1", 789, "5")
    up := try ZeroRun(&ar, "0.1", 788, "1")
    down := "0.1"
    Assert(try RoundedFrac(&ar, above, 790, 1, RoundingMode.HalfEven) == up)
    Assert(try RoundedFrac(&ar, above, 790, 1, RoundingMode.HalfTrunc) == up)
    Assert(try RoundedFrac(&ar, tie, 790, 1, RoundingMode.HalfEven) == down)
    Assert(try RoundedFrac(&ar, tie, 790, 1, RoundingMode.HalfTrunc) == down)
}

test "DecVal.FromStr saturates exponents beyond MaxDecExp without panic" (sys: &System) {
    var ar := try Arena.New(sys.heap)
    defer ar.Free()

    big := DecVal.FromStr("1e99999999999999999999")
    Assert(big.kind == DecKind.Infinity && !big.neg)
    neg_big := DecVal.FromStr("-1e+99999999999999999999")
    Assert(neg_big.kind == DecKind.Infinity && neg_big.neg)
    huge := DecVal.FromStr("1e999999999999999999999999999999999999999999")
    Assert(huge.kind == DecKind.Infinity)

    tiny := DecVal.FromStr("1e-99999999999999999999")
    Assert(tiny.IsZero() && !tiny.neg)
    Assert(try RoundedFrac(&ar, "1e-99999999999999999999", 3, 1, RoundingMode.Ceil) == "0")
    neg_tiny := DecVal.FromStr("-1e-99999999999999999999")
    Assert(neg_tiny.IsZero() && neg_tiny.neg)
    Assert(try RoundedFrac(&ar, "-1e-99999999999999999999", 3, 1, RoundingMode.Floor) == "0")

    zero := DecVal.FromStr("0e99999999999999999999")
    Assert(zero.kind == DecKind.Finite && zero.IsZero())
}

test "DecVal.FromStr bounds the written exponent at MaxDecExp" (sys: &System) {
    var ar := try Arena.New(sys.heap)
    defer ar.Free()

    // A short string must not expand to an unbounded number of digits.
    Assert(DecVal.FromStr("1e100000000").kind == DecKind.Infinity)
    Assert(DecVal.FromStr("1e-100000000").IsZero())

    // The bound is on the leading digit's exponent: |exp| <= 10000 stays finite.
    top := DecVal.FromStr("9.99e10000")
    Assert(top.kind == DecKind.Finite && top.dec_pos == 10_001)
    Assert(DecVal.FromStr("1e10001").kind == DecKind.Infinity)
    Assert(DecVal.FromStr("10e10000").kind == DecKind.Infinity)
    Assert(DecVal.FromStr("0.001e10003").dec_pos == 10_001)
    bottom := DecVal.FromStr("1e-10000")
    Assert(bottom.kind == DecKind.Finite && bottom.dec_pos == -9_999)
    under := DecVal.FromStr("-1e-10001")
    Assert(under.IsZero() && under.neg)

    // The f64 range stays finite.
    Assert(DecVal.FromStr("1.7976931348623157e308").dec_pos == 309)
    Assert(DecVal.FromStr("5e-324").dec_pos == -323)

    // Digits alone never overflow, and an exponent that cancels them is exact.
    long_int := DecVal.FromStr(try ZeroRun(&ar, "1", 10_005, ""))
    Assert(long_int.kind == DecKind.Finite && long_int.dec_pos == 10_006)
    long_frac := DecVal.FromStr(try ZeroRun(&ar, "0.", 10_005, "1"))
    Assert(long_frac.kind == DecKind.Finite && long_frac.dec_pos == -10_005)
    cancel := DecVal.FromStr(try ZeroRun(&ar, "0.", 20_000, "1e20000"))
    Assert(cancel.kind == DecKind.Finite && cancel.dec_pos == 0)
    Assert(try RoundedFrac(
        &ar,
        try ZeroRun(&ar, "0.", 20_000, "25e20000"),
        1,
        1,
        RoundingMode.HalfEven,
    ) == "0.2")
}

test "DecVal never prints the sticky digit" (sys: &System) {
    var ar := try Arena.New(sys.heap)
    defer ar.Free()

    // 901 integer digits: rounding keeps all of them, so the tail truncates.
    long := try ZeroRun(&ar, "1", 899, "1")
    want := try ZeroRun(&ar, "1", 900, "")
    Assert(try RoundedFrac(&ar, long, 0, 1, RoundingMode.HalfExpand) == want)
    Assert(try RoundedFrac(&ar, long, 0, 1, RoundingMode.Ceil) == want)
    Assert(try DecVal.FromStr(long).RawDecimalStr(&ar, 1) == want)
    sig := DecVal.FromStr(long).RoundSig(1, 21, RoundingMode.HalfExpand)
    Assert(try sig.RawDecimalStr(&ar, 1) == want)
}
