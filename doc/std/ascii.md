# std.ascii

Use `std.ascii` to read byte-oriented fields such as HTTP tokens, URL components and hexadecimal identifiers. It works on any byte sequence. It never decodes UTF-8. For Unicode text, see [std.text](text.md).

## Read a hex pair

A zero digit is a valid result. Use the optional result to distinguish it from a missing or invalid digit. The caller decides whether to report a syntax error, keep the original spelling or stop scanning.

```mk
// verdict: ok
import std.ascii

Pair(s: []u8): ?u8 {
    if s.Len() != 2 {
        return none
    }
    hi := ascii.HexValue(s[0]) else return none
    lo := ascii.HexValue(s[1]) else return none
    return some((hi << 4) | lo)
}

export Main(sys: &System) {
    Assert(Pair("4D".AsBytes()).Must() == b'M')
    Assert(Pair("00".AsBytes()).Must() == 0)
    Assert(Pair("4g".AsBytes()).IsNone())
    Assert(ascii.EqualFold("GET".AsBytes(), "get".AsBytes()))
}
```

## Cost and ownership

`IsAlpha`, `IsDigit`, `Lower` and `HexValue` take one byte and run in constant time. Bytes above 127 are neither ASCII letters nor digits. `Lower` leaves them unchanged and `HexValue` returns `none`.

`EqualFold` borrows both slices for the call. It checks the lengths first, then compares bytes in order until the first difference after folding A through Z. For example, the UTF-8 spellings of `Å` and `å` differ. The comparison takes constant time for unequal lengths and at most one pass for equal lengths. It makes no copies of the slices' contents.

All five functions use constant space, allocate nothing, never suspend and can run at compile time. The caller supplies the grammar for whitespace, separators and allowed lengths.

## API

<!-- api:begin -->
Stability: Stable.

### `EqualFold`

```
export nosuspend noalloc EqualFold(a: []u8, b: []u8): bool
```

Compares two borrowed slices, ignoring ASCII letter case. All other
bytes must match exactly. Stops at the first difference. O(1) for
different lengths, O(n) worst case with O(1) space. Retains neither slice.

### `HexValue`

```
export nosuspend noalloc HexValue(c: u8): ?u8
```

Decodes a single hexadecimal digit in either case. Returns none for
every byte outside 0–9, A–F and a–f. O(1).

### `IsAlpha`

```
export nosuspend noalloc IsAlpha(c: u8): bool
```

True for A through Z and a through z. O(1).

### `IsDigit`

```
export nosuspend noalloc IsDigit(c: u8): bool
```

True for 0 through 9. O(1).

### `Lower`

```
export nosuspend noalloc Lower(c: u8): u8
```

Maps A through Z to a through z. Returns every other byte unchanged. O(1).

<!-- api:end -->
