// Why: fixed-width MONEY and 38-digit DECIMAL share a row representation.
// What: tests of the MONEY wire order, signed limits, retained arena storage
// and lossless DECIMAL values beyond the fixed-width range.
// How: decode known high-word-first bytes and check the returned strings,
// then bound the backing chunks needed for a batch of the longest amounts.

import std.decimal
import std.mem

test "decimal MONEY decodes high words first and preserves all four places" (sys: &System) {
    col := Column(name: "amount", tds_type: TdsMoney, ..zero)
    min: [8]u8 = [0, 0, 0, 128, 0, 0, 0, 0]
    max: [8]u8 = [255, 255, 255, 127, 255, 255, 255, 255]
    var r := TokReader(data: &min, pos: 0, feed: none)
    v := try DecodeColValue(mut r, sys.arena, &col, DefaultLimits)
    match v {
        .Decimal(v: s) {
            Assert(s == "-922337203685477.5808")
            x := try decimal.Parse(s)
            Assert(x.Scale() == 4 && x.Coefficient() == -9_223_372_036_854_775_807 - 1)
        }
        _ { Assert(false) }
    }
    Assert(r.Rem() == 0)
    var p := TokReader(data: &max, pos: 0, feed: none)
    match try DecodeColValue(mut p, sys.arena, &col, DefaultLimits) {
        .Decimal(v: s) { Assert(s == "922337203685477.5807") }
        _ { Assert(false) }
    }
    Assert(p.Rem() == 0)
}

test "decimal MONEY batch retains the result strings in one arena chunk" (sys: &System) {
    c := mem.Counting.New(sys.heap.Alloc())
    var a := try Arena.NewIn(c.Alloc())
    onerr a.Free()
    for _ in 0..128 {
        s := try FormatMoneyScaled(&a, -9_223_372_036_854_775_807 - 1)
        Assert(s == "-922337203685477.5808")
    }
    Assert(c.Live() == 1)
    a.Free()
    Assert(c.Live() == 0 && c.Bytes() == 0)
}

test "decimal MONEY refusal keeps the previous row and permits retry after reset" (sys: &System) {
    limit := mem.Limit.New(sys.heap.Alloc(), 4096)
    var a := try Arena.NewIn(limit.Alloc())
    onerr a.Free()
    first := try FormatMoneyScaled(&a, -50)
    var count := 0
    for count < 200 {
        _ = FormatMoneyScaled(&a, -9_223_372_036_854_775_807 - 1) else break
        count += 1
    }
    Assert(count > 0 && count < 200 && first == "-0.0050")
    a.Reset()
    Assert(try FormatMoneyScaled(&a, -50) == "-0.0050")
    a.Free()
    Assert(limit.Bytes() == 0)
}

test "decimal TDS keeps 38 digits outside the signed coefficient range" (sys: &System) {
    s := "9999999999999999999999999999999999.9999"
    d := try ParseDecimalStr(s)
    Assert(d.precision == 38 && d.scale == 4)
    text := try FormatDecimal128(sys.arena, 1, d.scale, d.words)
    Assert(text == s)
    _ = decimal.Parse(text) else e {
        match e {
            decimal.Overflow { return }
            _ { Assert(false) }
        }
    }
    Assert(false)
}
