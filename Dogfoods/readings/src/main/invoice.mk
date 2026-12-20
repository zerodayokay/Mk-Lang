// Why: decimal meter rolls and integral allocations both need precise
// arithmetic. The intermediate numerator may exceed one machine word.
// What: compute a change in amount and apportion whole units.
// How: keep the decimal scale, and check wide division by reconstructing
// the numerator from the quotient and remainder without losing a carry.

import std.decimal
import std.json
import std.math

Quote(sys: &System): Problem!void {
    args := sys.args
    if args.Len() != 5 { fail Invalid }
    before := try decimal.Parse(args[2])
    after := try decimal.Parse(args[3])
    price := try decimal.Parse(args[4])
    if price.Coefficient() < 0 || after.Less(&before) { fail Invalid }
    diff := try after.Sub(before)
    charge := try diff.Mul(price)
    if before.Eq(&after) && charge.Coefficient() != 0 { fail Inconsistent }
    try sys.Print("delta {diff} charge {charge}\n", (diff, charge))
}

Unsigned(s: str): Invalid!u64 {
    var d := json.Decoder.New(s)
    result := d.ReadU64() else fail Invalid
    d.End() else fail Invalid
    return result
}

Fits[T: math.Integer + Plain](x: T, y: T, credit: T): bool {
    product := math.MulOverflow(x, y)
    if product.overflow { return false }
    result := math.AddOverflow(product.value, credit)
    return !result.overflow
}

struct Portion {
    quotient: u64
    remaining: u64
    wide: bool
}

Allocate(count: u64, factor: u64, credit: u64, divisor: u64): Problem!Portion {
    if divisor == 0 { fail Invalid }
    p := math.MulWide(count, factor)
    low := math.AddCarry(p.lo, credit, 0)
    high := math.AddCarry(p.hi, 0, low.carry)
    // DivWide requires a representable quotient.
    if high.carry != 0 || high.sum >= divisor { fail Invalid }
    result := math.DivWide(high.sum, low.sum, divisor)
    used := math.MulWide(result.q, divisor)
    rem := math.SubBorrow(low.sum, used.lo, 0)
    top := math.SubBorrow(high.sum, used.hi, rem.borrow)
    if top.borrow != 0 || top.diff != 0 || rem.diff != result.r || result.r >= divisor {
        fail Inconsistent
    }
    narrow := Fits(count, factor, credit)
    if narrow != (high.sum == 0) { fail Inconsistent }
    return Portion(quotient: result.q, remaining: result.r, wide: !narrow)
}

ShareOf(sys: &System): Problem!void {
    args := sys.args
    if args.Len() != 6 { fail Invalid }
    result := try Allocate(
        try Unsigned(args[2]),
        try Unsigned(args[3]),
        try Unsigned(args[4]),
        try Unsigned(args[5]),
    )
    try sys.Print(
        "quotient {q} remainder {r} wide {wide}\n",
        (q: result.quotient, r: result.remaining, wide: result.wide),
    )
}
