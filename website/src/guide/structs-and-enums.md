---
description: Structs with named fields and C layout, enums with payloads and tag types, records as structural types, destructuring, and exported fields.
---

# Structs, enums and records

## Structs

A `struct` groups named fields. You build one by calling its name with every field named—or with **field shorthand** when a local already has the field's name—or by filling the remaining zero-valid fields with `..zero`.

```mk
// verdict: ok
struct Vec2 {
    x: f64
    y: f64
}

struct Particle {
    pos: Vec2
    vel: Vec2
    mass: f64
}

struct Config {
    host: str
    port: u16
    tls: bool
    max_conns: int
}

MakeVec(x: f64, y: f64): Vec2 {
    return Vec2(x, y) // shorthand for Vec2(x: x, y: y)
}

Step(p: Particle, dt: f64): Particle {
    pos := Vec2(x: p.pos.x + p.vel.x * dt, y: p.pos.y + p.vel.y * dt)
    return Particle(pos, vel: p.vel, mass: p.mass) // shorthand and named fields mix freely
}

Parts(v: Vec2): f64 {
    Vec2(x, ..) := v // partial destructuring: bind x, skip remaining non-linear fields
    return x
}

Defaults(): (origin: Vec2, cfg: Config) {
    origin := Zero[Vec2]()                               // all zero-valid fields set to zero
    cfg := Config(host: "127.0.0.1", port: 8080, ..zero) // tls = false, max_conns = 0
    return (origin, cfg)
}
```

- **Field shorthand**: `Vec2(x, y)` is short for `Vec2(x: x, y: y)`, and also works in enum variants (`Shape.Rect(w, h)`) and errors (`NotFound(id)`). Only bare identifiers matching a field name use shorthand; positional expressions like `Vec2(1.0, 2.0)` are rejected (`E0305`).
- **Partial destructuring (`..`)**: `Vec2(x, ..) := v` binds selected fields and skips the rest, and `Vec2(..) := v` skips all fields (still checking field visibility). `Plain` and `Unique` fields may be skipped; omitting a `Linear` field is an error (`E0408`) so no resource can be silently dropped.
- **Explicit zero initialization (`Zero[T]()` and `..zero`)**: `Zero[T]()` (or inferred `Zero()` when an expected type is known) produces an all-zero value for any zero-valid (`Zero`) type. In a struct, variant or error constructor, `..zero` as the last argument zero-fills every omitted field, provided each omitted field is `Zero`; non-zero-valid fields such as `str`, slices, references or linear values must still be supplied explicitly (`E0701` otherwise).
- Leaving out a field without `..zero` is an error (`E0305`).
- Fields are private to the module unless marked `export`, even when the struct itself is exported: `export struct Vec2 { export x: f64 }`.
- A struct is laid out as in C: its fields in order, each at its natural alignment. `packed struct` removes the padding, and `align(64) struct` raises the alignment ([layout](/reference/language/declarations#layout)).
- A struct copies or moves according to its fields: one that holds a file is linear without saying so ([kinds](./memory#plain-unique-and-linear-values)).

```mk
// verdict: reject E0305
struct Size {
    w: int
    h: int
}

Square(n: int): Size {
    return Size(w: n) // <- E0305
}
```

## Enums

An `enum` is a choice between variants, each with its own fields or none. A value names the type, as in `Shape.Empty`. Where the type is already known, in a pattern and in most expressions, `.Empty` is enough: an argument, a field, a `return`, an assignment, the other side of `==`.

```mk
// verdict: ok
enum Shape {
    Circle(r: f64)
    Rect(w: f64, h: f64)
    Empty
}

enum Level: u8 { // an explicit tag type and values, for C and file formats
    Debug = 1
    Info = 2
    Error = 3
}

Area(s: Shape): f64 {
    return match s {
        .Circle(r) { 3.14159 * r * r }
        .Rect(w, h) { w * h }
        .Empty { 0.0 }
    }
}

export Main(sys: &System): WriteError!void {
    a := Area(Shape.Rect(w: 2.0, h: 3.0))
    b := Area(.Circle(r: 1.0)) // the parameter's type is Shape, so its name may be left out
    tag := u8(Level.Info)      // an enum with a tag type converts to it
    try sys.Print("{a} {b} {tag}\n")
}
```

```text
6 3.14159 2
```

- A `match` on an enum must name every variant or end with `_`.
- A variant's fields bind by name: `.Rect(w: width, h: height)` renames them, `.Rect(w, ..)` binds `w` and skips remaining non-linear fields, and `.Rect(..)` or `.Rect` skips all non-linear fields. Constructing a variant also supports field shorthand (`Shape.Rect(w, h)`) and `..zero` for zero-valid omitted fields.
- An enum without payloads compares with `==` and converts to its tag type (`u8(Level.Info)`). Payload enums may also declare an explicit integer tag type (`enum Op: u8 { Imm(v: i32), Add }`) to control layout, and are tested with `match` or `s is .Empty`.
- `open enum` lets a library add variants in a later release, so a `match` on one from another package needs a `_` arm ([open sets](/guide/codebase#open-sets)).

## Records

A record is a struct with no name: `(name: str, age: int)`. Two records with the same fields are the same type. Records carry several results from a function, and hold the arguments of `Print`.

```mk
// verdict: ok
type Span = (lo: int, hi: int)

Widen(s: Span, by: int): Span {
    return (lo: s.lo - by, hi: s.hi + by)
}

Width(s: Span): int {
    (lo, hi) := s
    return hi - lo
}
```

A record field written alone, `(lo)`, is short for `(lo: lo)`. A record destructures by field name, never by position.

## Choosing between them

| Use | When |
|---|---|
| `struct` | A named type with its own methods and invariants |
| `enum` | A value that is one of several shapes |
| record | A small, unnamed group of values, such as several results |
| `error` | A failure a function can report ([errors](./errors#declaring-errors)) |

Nothing has a constructor function by default. By convention a type that needs setup gets a `Type.New(...)` function ([methods](./methods-and-interfaces#methods)).

## Next

[Methods and interfaces](./methods-and-interfaces).
