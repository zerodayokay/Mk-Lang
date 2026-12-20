// Why: negating a minimum signed value overflows even for display.
// What: check unsigned date digits and the signed GMT prefix.
// How: ask the pattern helpers for their widest possible inputs.

import blob

test "Intl limits format signed minima without negating them" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    p := blob.BakedMinimal()
    low: i64 = -9_223_372_036_854_775_807 - 1
    Assert(try FormatDigitsPadded(&a, &p, "latn", low, 1) == "9223372036854775808")
    Assert(try FormatOffsetName(&a, &p, "latn", -2_147_483_647 - 1, true) == "GMT-596523:14")
}
