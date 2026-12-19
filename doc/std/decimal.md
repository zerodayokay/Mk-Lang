# std.decimal

Use `std.decimal` for fixed-width prices, amounts and decimal database fields. A `Decimal` holds an `i64` coefficient and a scale from 0 through 18. The scale counts digits after the point. For example, `decimal.New(1250, 2)` makes `12.50`. The module is [Provisional](README.md#9-stability).

## Reading amounts

`decimal.Parse` reads an optional `+` or `-`, one or more ASCII digits, and optionally a point followed by one or more digits. It accepts leading zeros. Spaces, separators, exponents, `.5` and `1.` are errors. Parsing uses integer arithmetic and keeps every fractional place, including zeros. The sign of zero is discarded.

The range depends on the scale. At scale 0 it is the full signed 64-bit range. At scale 2 it runs from `-92233720368547758.08` to `92233720368547758.07`. At scale 18 it runs from `-9.223372036854775808` to `9.223372036854775807`. A trailing zero that would put the coefficient out of range causes `Overflow`.

To accept a payment in whole cents, ask for exact conversion. This accepts `1.230` as 123 cents and fails with `Inexact` on `1.231`. If a file also requires at most two places in the input, check `value.Scale()` before rescaling.

```mk
// verdict: ok
import std.decimal

Cents(s: str): decimal.Syntax|decimal.InvalidScale|decimal.Overflow|decimal.Inexact!i64 {
    value := try decimal.Parse(s)
    cents := try value.Rescale(2, decimal.Rounding.Exact)
    return cents.Coefficient()
}
```

## Choosing how to round

Increasing the scale appends zeros. Reducing the scale applies the requested mode once, to the entire discarded part. The table shows the result at scale 2.

| `decimal.Rounding` | Rule | `-1.245` | `-1.255` | `1.246` |
|---|---|---|---|---|
| `Exact` | Reject any lost value | `Inexact` | `Inexact` | `Inexact` |
| `TowardZero` | Drop excess places | `-1.24` | `-1.25` | `1.24` |
| `HalfEven` | Nearest, ties to the even coefficient | `-1.24` | `-1.26` | `1.25` |
| `HalfAway` | Nearest, ties away from zero | `-1.25` | `-1.26` | `1.25` |

## Arithmetic and keys

`Add` and `Sub` return the greater operand scale. They account for cancellation before checking the result, even if an operand on its own would overflow at that scale. `Mul` returns the sum of the scales. Each operation preserves its result scale or fails. For example, multiplying `1.20` by `2.0` yields `2.400`.

```mk
// verdict: ok
import std.decimal

Invoice(
    price: decimal.Decimal,
    quantity: i64,
    shipping: decimal.Decimal,
): decimal.InvalidScale|decimal.Overflow!decimal.Decimal {
    units := try decimal.New(quantity, 0)
    subtotal := try price.Mul(units)
    return try subtotal.Add(shipping)
}
```

`a.Cmp(b)` returns `-1`, `0` or `1` in numeric order. Use `a.Eq(&b)` and `a.Less(&b)` for equality and strict ordering. Hashing removes fractional trailing zeros first. A `Map` treats `1.00` and `1.0` as one key, and every scale of zero as one key. Check `Scale()` as well when the distinction matters.

## Text and storage

`Decimal` is a plain value with no loan on the input. A format hole writes the number with its full scale in one call to `Writer.Bytes`. The writer controls partial output on `WriteError`. For a database parameter, `FormatInto` writes the same text into the suffix of a caller's 21-byte array, leaving the prefix untouched. A sign, 19 digits and the point fit. The returned `str` borrows that array. Copy it with `a.Dup` to keep the text after the buffer goes out of scope.

```mk
// verdict: ok
import std.decimal

Stored(a: &Arena, d: decimal.Decimal): OutOfMemory!str from a {
    var buf: [21]u8 = Zero()
    return try a.Dup(d.FormatInto(mut buf))
}
```

```mk
// verdict: reject E0603
import std.decimal

Bad(d: decimal.Decimal): str {
    var buf: [21]u8 = Zero()
    return d.FormatInto(mut buf) // <- E0603
}
```

SQL Server `MONEY` and `SMALLMONEY` fit at scale 4. SQL Server `DECIMAL` can have 38 digits, and PostgreSQL `NUMERIC` can exceed both bounds or hold a special value. Both [drivers](../kits.md) keep their exact text interfaces. Parse the text only where the field fits this range. For localized output, pass the exact text to the `intl` Kit. Its `DecVal` handles display precision and formatting rules.

## Failures and cost

| Error | Meaning |
|---|---|
| `Syntax(offset)` | The first invalid byte, counting from zero, or the input length for a missing final digit |
| `InvalidScale(scale)` | Scale outside 0 through 18. Parsing reports 19 on the first excess fractional digit |
| `Overflow` | The coefficient at the specified scale falls outside `i64` |
| `Inexact` | A nonzero digit would be discarded in `Exact` mode |

Parsing reports the first error it encounters. `Rescale` and `Mul` check the requested or computed scale before the coefficient. Failure leaves the operands unchanged. Parsing takes O(input bytes) time and constant space. Every other operation takes bounded work and space, with at most 18 scale steps. The module allocates nothing. Any storage allocated by a caller's writer or arena belongs to that caller.

## API

<!-- api:begin -->
Stability: Provisional.

### `Decimal`

```
export struct Decimal
```

A signed coefficient times 10 to the power -scale. The scale is 0 through
18 and survives formatting. Equality, ordering and hashing use the value.
Plain, Send and Share. Zero is 0 at scale 0.

### `Decimal.Add`

```
export Decimal.Add(self, other: Decimal): Overflow!Decimal
```

- Errors: Overflow

Adds at the greater scale. Fails with Overflow if the result at that
scale does not fit. O(1), allocates nothing.

### `Decimal.Cmp`

```
export Decimal.Cmp(self, other: Decimal): int
```

Returns -1, 0 or 1 for less, equal or greater by value, even when
aligning the scales would overflow. O(1), allocates nothing.

### `Decimal.Coefficient`

```
export Decimal.Coefficient(self): i64
```

The signed integer at this scale. O(1), allocates nothing.

### `Decimal.FormatInto`

```
export Decimal.FormatInto(self, buf: mut [21]u8): str from buf
```

- Flows: The result borrows from buf.

Writes the signed decimal into the suffix of buf and returns that
suffix, preserving the scale. O(1), allocates nothing.

### `Decimal.Mul`

```
export Decimal.Mul(self, other: Decimal): InvalidScale|Overflow!Decimal
```

- Errors: InvalidScale(scale: int), Overflow

Multiplies exactly at the sum of the scales. Fails with InvalidScale
above 18, then Overflow if the coefficient does not fit. O(1), allocates nothing.

### `Decimal.Rescale`

```
export Decimal.Rescale(self, scale: int, mode: Rounding): InvalidScale|Overflow|Inexact!Decimal
```

- Errors: InvalidScale(scale: int), Overflow, Inexact

Returns the value at scale using mode when digits are discarded.
Fails with InvalidScale outside 0 through 18, Overflow on growth past
i64, or Inexact on loss in Exact mode. O(1), allocates nothing.

### `Decimal.Scale`

```
export Decimal.Scale(self): int
```

The number of fractional places, including trailing zeros. O(1), allocates nothing.

### `Decimal.Sub`

```
export Decimal.Sub(self, other: Decimal): Overflow!Decimal
```

- Errors: Overflow

Subtracts other at the greater scale. Fails with Overflow if the result
at that scale does not fit. O(1), allocates nothing.

### `Inexact`

```
export error Inexact
```

Exact rescaling would discard a nonzero digit.

### `InvalidScale`

```
export error InvalidScale(scale: int)
```

A requested or computed scale falls outside 0 through 18.

### `New`

```
export New(coefficient: i64, scale: int): InvalidScale!Decimal
```

- Errors: InvalidScale(scale: int)

Makes coefficient times 10 to the power -scale. Fails with InvalidScale
outside 0 through 18. O(1), allocates nothing.

### `Overflow`

```
export error Overflow
```

The coefficient at the required scale does not fit an i64.

### `Parse`

```
export Parse(s: str): Syntax|InvalidScale|Overflow!Decimal
```

- Errors: Syntax(offset: int), InvalidScale(scale: int), Overflow

Reads an optional sign and ASCII digits, optionally followed by a point
and more digits. Fails on the first Syntax, InvalidScale (more than 18
fractional digits) or Overflow (coefficient outside i64). O(input bytes),
allocates nothing and borrows nothing from s.

### `Rounding`

```
export enum Rounding
```

Selects what to do when reducing the scale. Exact rejects any loss,
TowardZero drops the extra digits, and the two nearest modes break ties
toward an even coefficient or away from zero.

Variants:

- `Exact`
- `TowardZero`
- `HalfEven`
- `HalfAway`

### `Syntax`

```
export error Syntax(offset: int)
```

Invalid decimal spelling at a zero-based byte offset. The offset is
the input length when a required digit is missing at the end.

<!-- api:end -->
