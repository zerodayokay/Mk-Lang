# std.uuid

`std.uuid` stores a UUID in 16 bytes, in the order you read the hex pairs from left to right. The value owns its bytes and can be copied, compared, formatted or used as a map key. Parsing checks the spelling and accepts every bit pattern, including the nil UUID. It imposes no version or variant requirement.

## A new random UUID

`uuid.Random(io)` makes a UUID of version 4, in the variant of [RFC 9562](https://www.rfc-editor.org/rfc/rfc9562): 122 bits from the system's random source, and six that name the version and the variant. Like `Io.Random`, it fails with `Canceled` in a cancelled scope. Under [`std.sim`](sim.md) the seed decides the bytes, so a test gets the same UUIDs on every run.

```mk
// verdict: ok
import std.uuid

export Main(sys: &System): Canceled|WriteError!void {
    id := try uuid.Random(sys.io)
    octets := id.Bytes()
    try sys.Print("version {v}\n", (v: octets[6] >> 4))
}
```

```text
version 4
```

Version 4 UUIDs have no order in time: as keys of a sorted index they scatter new rows over all of it.

## From text to a value

`uuid.Parse` requires the four hyphens in the usual positions. Use `uuid.ParseCompact` when a protocol calls for exactly 32 digits without separators. Both accept upper and lower case ASCII hex. Neither skips whitespace or strips braces.

```mk
// verdict: ok
import std.uuid

const Id = uuid.Parse("00112233-4455-6677-8899-AABBCCDDEEFF").Must()

export Main(sys: &System): OutOfMemory|WriteError!void {
    var owners := Map[uuid.Uuid, str].New(sys.arena)
    try owners.Set(Id, "Ada")
    key := uuid.ParseCompact("00112233445566778899aabbccddeeff").Must()
    owner := *owners.Get(&key).Must()
    try sys.Print("{key} belongs to {owner}\n", (key, owner))
}
```

```text
00112233-4455-6677-8899-aabbccddeeff belongs to Ada
```

The parsers first check the byte length. The grouped parser then checks all four separators. Both check digits in order. Each offset counts bytes from zero.

| Failure | Meaning |
|---|---|
| `BadLength(want, got)` | Expected 36 bytes for grouped text or 32 for compact text |
| `BadSeparator(offset)` | Expected a hyphen at byte 8, 13, 18 or 23 |
| `BadDigit(offset)` | A byte where a digit belongs fell outside `0–9`, `a–f` and `A–F` |

```mk
// verdict: ok
import std.uuid

FirstProblem(s: str): ?int {
    _ = uuid.Parse(s) else e {
        return match e {
            uuid.BadLength(want, got) { some(if got < want { got } else { want }) }
            uuid.BadSeparator(offset) { some(offset) }
            uuid.BadDigit(offset) { some(offset) }
        }
    }
    return none
}
```

## Formatting into a buffer

`WriteText` writes 36 lowercase bytes with hyphens, leaves any spare bytes untouched and returns a `str` borrowing the destination. There is no trailing NUL. A short buffer stays untouched and `TooSmall(got)` reports its length. Reuse the buffer after the last use of the text.

```mk
// verdict: ok
import std.uuid

export Main(sys: &System): WriteError!void {
    id := Zero[uuid.Uuid]()
    var buf: [uuid.TextLen]u8 = Zero()
    s := id.WriteText(mut buf).Must()
    try sys.Print("{s}\n", (s))
    _ = id.WriteText(mut buf[..8]) else {
        Assert(buf[0] == b'0')
        return
    }
    Panic("eight bytes cannot hold a UUID")
}
```

```mk
// verdict: reject E0502
import std.uuid

ChangeWhileRead(id: uuid.Uuid) {
    var buf: [uuid.TextLen]u8 = Zero()
    text := id.WriteText(mut buf).Must()
    buf[0] = b'f' // <- E0502
    Assert(text.Len() == uuid.TextLen)
}
```

The UUID operations take bounded work and allocate nothing. Only `Random` needs an `Io`; a [freestanding](../reference.md#freestanding) program has the others. `Eq` compares all 16 bytes and `Hash` feeds them to the map's hasher in network order. `Format` uses a 36-byte stack buffer and calls `Writer.Bytes` once. The writer controls its own storage and can return `WriteError`.

## Bytes and database columns

`uuid.FromBytes` and `id.Bytes()` copy a `[16]u8` by value. The [PostgreSQL](../../kits/pg/README.md) and [SQL Server](../../kits/mssql/README.md) Kits both accept those bytes in `Param.Uuid(v: id.Bytes())`. Both return them from `row.Uuid(col)`. The SQL Server Kit handles its mixed-endian wire representation internally.

Keep a database NULL distinct from an all-zero UUID. `row.UuidOpt(col)` returns `none` for NULL. A present nil UUID remains `some` and its `IsNil()` is true.

```mk
// verdict: ok
import std.uuid

Column(raw: ?[16]u8): ?uuid.Uuid {
    bytes := raw else return none
    return some(uuid.FromBytes(bytes))
}
```

## API

<!-- api:begin -->
Stability: Stable.

### `BadDigit`

```
export error BadDigit(offset: int)
```

Expected an ASCII hex digit at this zero-based byte offset.

### `BadLength`

```
export error BadLength(want: int, got: int)
```

The input has `got` bytes. The selected spelling requires `want`.

### `BadSeparator`

```
export error BadSeparator(offset: int)
```

A hyphen is missing at this zero-based byte offset in grouped text.

### `FromBytes`

```
export FromBytes(octets: [16]u8): Uuid
```

Copies the 16 bytes in network order. O(1), no allocation.

### `Parse`

```
export Parse(s: str): BadLength|BadSeparator|BadDigit!Uuid
```

- Errors: BadLength(want: int, got: int), BadSeparator(offset: int), BadDigit(offset: int)

Reads exactly 8-4-4-4-12 ASCII hex digits in either case, separated by
hyphens. Checks length, then the four separators, then digits left to
right. Returns a value independent of s. O(1), no allocation.

### `ParseCompact`

```
export ParseCompact(s: str): BadLength|BadDigit!Uuid
```

- Errors: BadLength(want: int, got: int), BadDigit(offset: int)

Reads exactly 32 ASCII hex digits in either case, without separators.
Checks length before digits. Returns a value independent of s.
O(1), no allocation.

### `Random`

```
export Random(io: Io): Canceled!Uuid
```

- Errors: Canceled

A new UUID of version 4, in the variant of RFC 9562: 122 bits are random
bytes from io, and the other six say which version and variant it is. One Io
call (Io.Random), so it fails with Canceled when the task's scope is
cancelled. O(1), no allocation.

### `TextLen`

```
export const TextLen: int = 36
```

The byte length of the lowercase 8-4-4-4-12 spelling, without a terminator.

### `TooSmall`

```
export error TooSmall(got: int)
```

The output has `got` bytes. WriteText needs TextLen and wrote nothing.

### `Uuid`

```
export struct Uuid
```

A plain 16-byte UUID in network order. Every bit pattern is valid.
Zero[Uuid]() is the nil UUID. Use ?Uuid and none for a missing value.

### `Uuid.Bytes`

```
export Uuid.Bytes(&self): [16]u8
```

Returns an independent copy in network order. O(1), no allocation.

### `Uuid.IsNil`

```
export Uuid.IsNil(&self): bool
```

True exactly when all 16 bytes are zero. O(1), no allocation.

### `Uuid.WriteText`

```
export Uuid.WriteText(&self, dst: mut []u8): TooSmall!str from dst
```

- Flows: The result borrows from dst.
- Errors: TooSmall(got: int)

Writes TextLen lowercase grouped bytes and returns that prefix borrowing
dst. Leaves the suffix untouched. On TooSmall leaves all of dst untouched.
O(1), no allocation.

<!-- api:end -->
