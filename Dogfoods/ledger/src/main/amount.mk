// Why: quantization happens at import. Reports and exports use the
// recorded units, even after the workstation changes its rounding policy.
//
// What: currency scales, exact input, canonical source amount and totals.
//
// How: rescale a positive decimal exactly once per transfer. Bound each
// currency's gross turnover so sums of either account leg fit in i64.

import std.decimal

const Currencies = ["EUR", "GEL", "JPY", "KWD", "USD"]
const Places = [2, 2, 0, 3, 2]

Currency(code: str): ?int {
    for i in 0..Currencies.Len() {
        if code == Currencies[i] { return some(i) }
    }
    return none
}

Rule(name: str): ?decimal.Rounding {
    return match name {
        "exact" { some(decimal.Rounding.Exact) }
        "half_even" { some(decimal.Rounding.HalfEven) }
        "half_away" { some(decimal.Rounding.HalfAway) }
        _ { none }
    }
}

struct Amount {
    original: decimal.Decimal
    units: i64
    rounded: bool
}

Quantize(value: str, scale: int, rounding: str, line: i64): Rejected!Amount {
    mode := Rule(rounding) else fail Rejected(line, reason: "unknown rounding policy")
    raw := decimal.Parse(value) else fail Rejected(line, reason: "invalid decimal amount")
    if raw.Coefficient() <= 0 { fail Rejected(line, reason: "amount must be positive") }
    result := raw.Rescale(scale, mode) else e {
        match e {
            decimal.Inexact { fail Rejected(line, reason: "amount needs rounding") }
            _ { fail Rejected(line, reason: "amount exceeds the currency range") }
        }
    }
    if result.Coefficient() == 0 { fail Rejected(line, reason: "amount rounds to zero") }
    return Amount(original: raw, units: result.Coefficient(), rounded: raw.Cmp(result) != 0)
}

// Identity uses the input's exact value, even when two different values
// round to the same minor units. Drop insignificant fractional zeros.
Canonical(value: decimal.Decimal, buf: mut [21]u8): str from buf {
    var exact := value
    for exact.Scale() > 0 && exact.Coefficient() % 10 == 0 {
        exact = exact.Rescale(exact.Scale() - 1, decimal.Rounding.Exact).Must()
    }
    return exact.FormatInto(buf)
}

struct Turnover {
    units: [5]i64
    count: int
}

const MaxEntries = 1_000_000

Turnover.Add(mut self, code: str, units: i64, line: i64): Rejected!void {
    if self.count >= MaxEntries { fail Rejected(line, reason: "ledger entry limit") }
    currency := Currency(code) else fail Rejected(line, reason: "unsupported currency")
    scale := Places[currency]
    prior := decimal.New(self.units[currency], scale).Must()
    next := decimal.New(units, scale).Must()
    combined := prior.Add(next) else fail Rejected(line, reason: "currency turnover overflow")
    self.units[currency] = combined.Coefficient()
    self.count += 1
}

Turnover.Same(&self, other: &Turnover): bool {
    if self.count != other.count { return false }
    for i in 0..Currencies.Len() {
        if self.units[i] != other.units[i] { return false }
    }
    return true
}
