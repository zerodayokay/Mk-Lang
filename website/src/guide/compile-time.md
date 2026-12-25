---
description: Compile-time evaluation with ordinary Mk code, branching on the target, fields loops over a struct, and generators that write code for a type with gen.
---

# Compile-time code

A `const` initializer runs ordinary Mk while the program compiles. It can call functions without special markers. Evaluation has a step budget and cannot perform I/O. If the evaluation runs out of steps, compilation stops with an error.

## Constants computed by the compiler

```mk
// verdict: ok
Crc32Table(): [256]u32 {
    var t: [256]u32 = [0; 256]
    for i in 0..256 {
        var c := Cast[u32](i)
        for _ in 0..8 {
            c = if c & 1 == 1 { 0xEDB88320 ^ (c >> 1) } else { c >> 1 }
        }
        t[i] = c
    }
    return t
}

const Crc32 = Crc32Table() // computed once, while compiling; the program holds only the table

PageSize(): int {
    if Target.arch == .Arm64 { // a constant condition: the dead branch emits no code
        return 16384
    }
    return 4096
}
```

- `Crc32Table` is an ordinary function. Called in a `const`, it runs in the compiler, and the executable contains only the 256 numbers.
- `Target` describes the platform being compiled for. A condition on it is a constant, so the branch not taken produces no code.
- A compile-time evaluation runs on a step budget. Raise it for one constant with `fuel` ([fuel](/reference/language/compile-time#fuel)).

## Visiting a struct's fields

A `fields` loop visits each field of a struct, by name and by reference, under a `Fields[B]` bound:

```mk
// verdict: ok
struct Config {
    export host: str
    export port: int
    export debug: bool
}

Dump[A: Fields[Format] + Plain](w: mut Writer, x: A): WriteError!void {
    for name, value in fields(&x) {
        try {
            w.Str(name)
            w.Str("=")
            value.Format(w)
            w.Str("\n")
        }
    }
}

export Main(sys: &System): WriteError!void {
    var out := sys.Stdout()
    try Dump(mut out, Config(host: "localhost", port: 8080, debug: false))
    // prints host=localhost, port=8080 and debug=false, one per line
}
```

```text
host=localhost
port=8080
debug=false
```

The loop is unrolled at compile time, so each `value` has its own field's type. It visits a struct's fields in declaration order. Use `fields(mut x)` to visit mutable references to each field, or `fields(&a, &b)` to walk two structs of the same type in lockstep.

## Generators

A `gen` line runs a generator at compile time. The compiler checks the Mk code it produces just like code you write yourself. Save this example as `color.mk` to generate equality, hashing and JSON conversion for an RGB color.

```mk
// verdict: ok
import std.derive
import std.json

struct Color {
    export r: u8
    export g: u8
    export b: u8
}

gen derive.Eq(Color)
gen derive.Hash(Color)
gen json.Codec(Color)

export Main(sys: &System): json.Error|WriteError!void {
    text := "{\"r\":23,\"g\":61,\"b\":92}"
    ink := try Color.ParseJson(sys.arena, text)
    expected := Color(r: 23, g: 61, b: 92)
    Assert(ink.Eq(&expected))
    var out := sys.Stdout()
    try ink.FormatJson(mut out)
    try out.Str("\n")
}
```

```text
$ mk run color.mk
{"r":23,"g":61,"b":92}
```

`Color.ParseJson` reads directly into a `Color`. To reject unknown fields or duplicate keys, use `Color.ParseJsonWith` and [decode options](/reference/std/json#untrusted-input). For input whose shape varies, `json.ParseDom` builds a tree. The separate `json.DomCodec` generator adds `Color.FromDom` for reading an existing tree.

To find the source of a generated method, ask Mk to show its origin. To read all the generated code for the module, expand it.

```sh
mk explain-gen Color.ParseJson --root color.mk
mk expand main --root color.mk
```

The first command points back to `gen json.Codec(Color)` and the place where `std.json` emitted the method. Edit the type or generator inputs to change the generated code. The [agent workflow](./agent-workflow#parser-origin) shows the JSON fields a tool can read.

## Library generators

| Generator | Writes |
|---|---|
| `derive.Eq`, `derive.Hash`, `derive.Format` | Implementations of the interface, field by field, with `/// derive: skip` support ([std.derive](/reference/std/derive)) |
| `json.Codec` | Typed JSON reading and writing, with `/// json:` field directives ([std.json](/reference/std/json)) |
| `cli.Args` | A command-line parser from a struct ([std.cli](/reference/std/cli)) |
| `regex.Matcher` | A regular expression compiled to code ([std.regex](/reference/std/regex)) |
| `dyn.Of`, `dyn.OfShared` | Boxed types that dispatch through an interface ([std.dyn](/reference/std/dyn)) |

A generator of your own is an ordinary exported function in another module; [`std.codegen`](/reference/std/codegen) provides helpers for naming (`Snake`, `Pascal`, `SafeIdent`) and parsing `///` doc directives. It reads a type's fields and signatures, never function bodies, and emits Mk source with `quote` blocks. [Compile time](/reference/language/compile-time) shows how to write one.

## Next

[Unsafe code and C](./unsafe-and-c).
