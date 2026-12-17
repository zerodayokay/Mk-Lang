// Why: DecVal.FromI64 converts signed 64-bit integers to exact decimals for
// ECMA-402 formatting and must never panic on negative inputs including i64.Min.
//
// What: unit tests for DecVal.FromI64 across zero, positive, negative, i64.Max,
// i64.Min + 1, and i64.Min.
//
// How: verifies kind, sign, and exact RawDecimalStr output inside an Arena.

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
