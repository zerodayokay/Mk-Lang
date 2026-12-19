// Why: some PostgreSQL NUMERIC fields fit a fixed-scale amount and others
// need all of the original digits or the special value.
// What: tests of exact conversion and refusal outside std.decimal's range.
// How: decode known base-10000 groups through the driver's binary codec
// before opting into checked arithmetic on the resulting text.

import std.decimal

test "decimal conversion of binary NUMERIC preserves scale before rounding" (sys: &System) {
    // Weight 0, negative, scale 4, groups 1 and 2450.
    raw: [12]u8 = [0, 2, 0, 0, 64, 0, 0, 4, 0, 1, 9, 146]
    s := try DecodeNumericBinary(sys.arena, &raw)
    Assert(s == "-1.2450")
    d := try decimal.Parse(s)
    Assert(d.Coefficient() == -12450 && d.Scale() == 4)
    x := try d.Rescale(2, decimal.Rounding.HalfEven)
    y := try d.Rescale(2, decimal.Rounding.HalfAway)
    Assert(x.Coefficient() == -124 && y.Coefficient() == -125)
    var buf: [21]u8 = Zero()
    Assert(d.FormatInto(mut buf) == s)
}

test "decimal conversion leaves wide NUMERIC and infinity available as text" (sys: &System) {
    // One group of value 1 with weight 5 denotes 10000^5.
    wide: [10]u8 = [0, 1, 0, 5, 0, 0, 0, 0, 0, 1]
    infinity: [8]u8 = [0, 0, 0, 0, 208, 0, 0, 0]
    a := try DecodeNumericBinary(sys.arena, &wide)
    b := try DecodeNumericBinary(sys.arena, &infinity)
    for s in [a, b] {
        _ = decimal.Parse(s) else e {
            match e {
                decimal.Overflow { Assert(s == "100000000000000000000") }
                decimal.Syntax(offset) { Assert(s == "Infinity" && offset == 0) }
                _ { Assert(false) }
            }
            continue
        }
        Assert(false)
    }
    Assert(a == "100000000000000000000" && b == "Infinity")
}
