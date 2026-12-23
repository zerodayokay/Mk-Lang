# std.json

`std.json` reads and writes JSON (RFC 8259) two ways. `gen json.Codec(T)` writes the code that reads JSON text straight into your own struct or enum, with no tree in between, and writes one back: `T.ParseJson` and `T.FormatJson`. `ParseDom` turns text into a `DomValue`, a tree you walk with `match` and a few lookup methods. Reach for the codec when the input has a fixed shape, which is the usual case and the cheaper one, and for `DomValue` when the shape is open or only partly known.

Read the [library guide](README.md) first. The cookbook has a recipe that reads a file: [Parse JSON into a struct](../cookbook.md#parse-json-into-a-struct).

```mk
// verdict: parse
import std.json
```

## Contents

- [The main pieces](#the-main-pieces)
- [Typed JSON with the codec](#typed-json-with-the-codec)
- [Untrusted input](#untrusted-input)
- [The Decoder](#the-decoder)
- [Field and variant directives](#field-and-variant-directives)
- [Parsing a tree](#parsing-a-tree)
- [Values](#values)
- [The WTF-8 mode](#the-wtf-8-mode)
- [Errors](#errors)
- [Memory and cost](#memory-and-cost)
- [Examples](#examples): [read and write a struct](#read-and-write-a-struct), [refuse what a struct does not expect](#refuse-what-a-struct-does-not-expect), [read a field by hand](#read-a-field-by-hand), [walk a value](#walk-a-value), [find what is wrong](#find-what-is-wrong)
- [API](#api)

## The main pieces

| Task | Use |
|---|---|
| Read and write your own type | `gen json.Codec(T)`, then `T.ParseJson` and `T.FormatJson` |
| Read untrusted text with limits | `T.ParseJsonWith(a, text, opts)` with a `DecodeOptions` |
| Read a type by hand, or one the codec cannot | `impl json.Decode for T` over a `Decoder`; `impl json.Json for T` to write it |
| Read a parsed tree into your type | `gen json.DomCodec(T)`, then `T.FromDom` |
| Parse text into a tree | `ParseDom`, which returns a `DomValue` |
| Look up a member | `DomValue.Get` |
| Read a leaf | `DomValue.Str`, `DomValue.Int`, `DomValue.Float`, `DomValue.F32`, or a `match` on the variant |
| Write a `DomValue` as JSON | `{v}` in a `Print`, or `DomValue.Format` |
| Write one string as a JSON string | `WriteStr` |
| Encode any codec type from generic code | the `Json` interface |
| Keep lone surrogates, as ECMAScript's `JSON.parse` does | `ParseDomWtf8`, which returns a `DomValueWtf8`; `WriteWtf8` for one string |

## Typed JSON with the codec

`gen json.Codec(T)`, for a struct or an enum `T`, writes:

- `impl json.Json for T`, whose `FormatJson(&self, w: mut Writer): WriteError!void` writes `T` as compact JSON;
- `impl json.Decode for T`, whose `DecodeJson(a: &Arena, d: mut json.Decoder): json.Error!T from a` reads one `T` at the decoder;
- `T.ParseJson(a: &Arena, text: str): json.Error!T from a`, which reads the whole text as one `T`, and refuses anything after it;
- `T.ParseJsonWith(a: &Arena, text: str, opts: json.DecodeOptions): json.Error!T from a`, the same with [limits](#untrusted-input).

`ParseJson` reads the text once, in order, straight into `T`. It builds no tree: what it keeps is `T` itself and the strings and lists in it.

A struct is an object of its fields, in declaration order, keyed by field name. A struct with no field writes `{}` and reads any object. An enum is tagged by variant name: a variant with no payload is the string `"V"`, and one with a payload `{"V": {fields}}`.

| Field type | JSON |
|---|---|
| `str` | a string |
| `bool` | `true` or `false` |
| the integers | a number with no fraction and no exponent, in the field's range, else `Mismatch`. `u64`, `uint` and the other unsigned types read decimal digits alone (no `-`, not even `-0`), so every integer the codec writes reads back |
| `f32`, `f64` | a number, read as the nearest `f32` or `f64` (no double rounding for `f32`); past the type's range is `Mismatch`. A negative zero is written as `-0.0`, so a reader that takes a number with no fraction for an integer keeps its sign. Every other finite value is written in its shortest digits, as `Print` writes it. A NaN or an infinity is written as `null`, which does not read back as a float |
| `?T` | the value, or `null` for `none` |
| `[]T`, `List[T]` | an array |
| another struct or enum | its own `FormatJson` and `DecodeJson`, so it needs its own `gen json.Codec` line, or a hand-written `impl json.Decode` and `impl json.Json` |

When reading:

- Members `T` has no field for are skipped: their grammar and depth are checked, and nothing is kept.
- A missing or `null` member of a `?T` field reads as `none`. Any other missing member is `Mismatch` at the object's `{`.
- A member named twice is read twice and the last one wins, unless `DecodeOptions.reject_duplicate_keys` is set.
- Every string is copied into `a`, so the result borrows `a` alone and the text may end first.
- The reader stops at the first fault in the text. A value of the wrong kind is skipped first, so a fault inside it is `Syntax` or `Depth`, and otherwise the value is `Mismatch` at its first byte. That skip does not look at keys, so with `reject_duplicate_keys` or `max_keys` a repeated key or too many keys inside such a value still fails as `Mismatch`.

Every field must be exported, since `DecodeJson` builds `T` from the JSON alone and a field has no default, unless marked `/// json: skip`. An unexported non-skipped field, an invalid `/// json:` directive, or a field whose type has no JSON form (`char`, `[N]T`, a reference, `json.DomValue`) is error E0903 at that field. A field of a struct or enum type with no `DecodeJson` of its own (no `gen json.Codec` line and no `impl json.Decode`) is E0905 in the written code.

`gen json.DomCodec(T)` writes the other way in: `T.FromDom(a: &Arena, v: &json.DomValue): json.Error!T from a`, which reads a `T` from a tree `ParseDom` built, for a program that already holds one. It reads what `ParseJson` reads, by the same rules, except that a `DomValue` keeps no offsets, so its `Mismatch` offset is -1, and it has no options. A field of a struct or enum type needs that type's own `gen json.DomCodec` line. `DomCodec` writes nothing else, so a type takes both lines to have both.

## Untrusted input

`ParseJsonWith` takes a `DecodeOptions`. `DecodeOptions.Default()` is what `ParseJson` uses; set the fields you need on a copy:

| Field | Default | Effect |
|---|---|---|
| `max_depth` | 512 (`MaxDepth`) | Arrays and objects nest at most this deep, counted from the text's top and through skipped members. Deeper is `Depth` at the bracket past it. Clamped to 0 to 512 |
| `max_keys` | 0, no limit | No object, a skipped one included, has more keys. `TooManyKeys` at the first key past the limit, before it is read |
| `reject_duplicate_keys` | `false` | A key repeated in one object is `DuplicateKey` at the repeat, in every object, skipped ones included. Keys are compared after their escapes are decoded, so `"\u0061"` repeats `"a"`. The same key in two different objects is no repeat |
| `reject_unknown_keys` | `false` | A key the struct being read does not declare is `UnknownKey` at the key. It applies to the objects read into a struct, not to what a hand-written `DecodeJson` skips |

With the defaults, a skipped member costs no allocation and a constant amount of stack. With `reject_duplicate_keys` or `max_keys`, each object inside a skipped member is read key by key, one recursive call per level, which `max_depth` bounds. Duplicates among a struct's own fields are found by one flag per field. Other keys are kept as spans of the text, up to 32 across the objects open at once. A key with an escape is kept the same way when it is at most 64 bytes long in the text, and is decoded again, into a buffer on the stack, each time it is compared, so an object with a few escaped keys allocates only the keys' decoded copies. Past that an object's keys move to a `coll.BTreeSet` in `a`, so a key costs O(log k) for an object of k keys, whatever the keys are.

Each level of such a skip takes about 1 KiB of stack in a dev build and less than 0.5 KiB in a release build (measured on x86-64 Windows). A task's default stack (1 MiB) and `Main`'s (16 MiB) hold all 512 levels in both, so a deeper text is `Depth`. A task given a smaller stack (`StackSize.Bytes`) can reach the stack limit, a panic, first: in 128 KiB a dev build skipped 96 levels but not 128, and a release build 300 but not 400. Lower `max_depth` for such a task.

## The Decoder

A `Decoder` is the reader `ParseJson` drives, and the one a hand-written `DecodeJson` gets. It is a view of the text and a position in it; it allocates nothing of its own. `Decoder.New(text)` reads with the default options, `Decoder.With(text, opts)` with others.

- `Peek` is the `Kind` of the value at the decoder: `Null`, `Bool`, `Number`, `String`, `Array` or `Object`. `Offset` is the byte offset there, after `Peek` the value's first byte.
- `ReadNull`, `TryNull`, `ReadBool`, `ReadI64`, `ReadU64`, `ReadIntRange`, `ReadUintRange`, `ReadF64`, `ReadF32` and `ReadNumber` read one scalar. The integer readers are the codec's strict ones. `ReadNumber` is the number's text, a view.
- `ReadStr` decodes a string into `a`; `ReadStrBorrowed` returns a view of the text when the string has no escape.
- `BeginObject`, then `NextKey` until it gives `none`, reads an object, with a value read or skipped after each key. `BeginArray`, then `NextElem` until it gives `false`, reads an array. Their cursors hold the offsets of the `{` or `[` and of the last key, and the count so far.
- `Repeated` is what a reader does on a key it has read before, `SkipUnknown` on a key it does not declare, and `SkipValue` skips a value; each applies the options.
- `Mismatched` is the error for a value of the wrong kind at the decoder: it skips the value and gives `Mismatch` at its start, or the `Syntax` or `Depth` inside it. Its skip does not check keys, so while `reject_duplicate_keys` or `max_keys` is set it then puts the decoder back at the value.
- `End` refuses anything but whitespace after the value.

A reader that fails leaves the decoder where it stopped. After a `Mismatch` from a scalar reader or `Mismatched`, the decoder is past the value with the default options, so a hand-written reader can try something else or go on. With `reject_duplicate_keys` or `max_keys` set, it is at the value's first byte instead (`Offset` is the `Mismatch` offset): a reader that recovers must call `SkipValue(a)`, which checks every object's keys, before it reads on. A reader that goes on without it meets the value where a `,` or a closing bracket should be, a `Syntax`, so a repeated key or too many keys in a mismatched value is never passed over.

## Field and variant directives

A struct field or enum variant payload field may carry a `/// json:` doc line (parsed by [`codegen.Directive`](codegen.md)) with comma-separated options:

| Directive | Effect |
|---|---|
| `/// json: "custom-name"` | Encode and decode the field under `"custom-name"` instead of the Mk field name |
| `/// json: optional` | For a `?T` field: omit the member from `FormatJson` when `none` (instead of writing `null`). Missing or `null` reads as `none`. On a non-`?T` field it is E0903 |
| `/// json: not_null` | For a `?T` field: a missing member reads as `none`, and `null` is `Mismatch`; `FormatJson` omits the member when `none`. On a non-`?T` field it is E0903 |
| `/// json: skip` | Omit the field from `FormatJson` and ignore it when reading, initializing it to its default (`none`, `false`, `""`, or `0`). Supported for `?T`, scalars (except `char`), and `str`; private fields are allowed when skipped. Other types are E0903 |

Options combine with commas, for example `/// json: "content-type", optional`. An unrecognized option or invalid string literal is E0903 at the field.

An enum variant may also carry `/// json: "custom-tag"` on the `///` lines directly above it to use `"custom-tag"` instead of the variant name in both `FormatJson` and reading. Only a quoted name is allowed on variants (E0903 on `skip`, `optional`, `not_null`, or empty names).

## Parsing a tree

`ParseDom(a, text)` reads one JSON text into a `DomValue` in the arena `a`. The grammar is exact, and the same for every reader of `std.json`: no comments, no trailing commas, no leading zeros, no `+` sign, and no bare control characters in a string.

- Numbers keep their text, so `ParseDom` never rounds. Read one with `Int`, `Float` or `F32` when you need it.
- A string without an escape is a view of `text`, not a copy. The signature says so with `text: str into a`: the text must live as long as the arena.
- A string with an escape is decoded into `a`. An escape that decodes to a lone surrogate (`"\ud800"`) is `Syntax`; [the WTF-8 mode](#the-wtf-8-mode) keeps it. `text` is a `str`, so it is UTF-8 already and the error set has no `Utf8Error`.
- Nesting deeper than 512 arrays and objects fails with `Depth`.
- Duplicate member names are kept in the `DomValue`; `Get` and `FromDom` take the last one.

Each level of nesting is one recursive call. A dev build's frames are larger, so on a task's default stack a dev build reaches the stack limit, a panic, before 512 levels. It parses 400 levels and panics on 512. Parse untrusted text in a release build, or bound its depth first.

## Values

A `DomValue` is one of six variants:

| Variant | Holds |
|---|---|
| `Null` | nothing |
| `Bool(b)` | a `bool` |
| `Number(text)` | the number's text, as written |
| `Text(s)` | the decoded string |
| `Array(items)` | a `List[DomValue]` |
| `Object(members)` | a `List[DomMember]`, each with a `key` and a `value`, in input order |

- `Get(key)` is the value of the last member named `key`, or `none` when there is none or the value is not an object.
- `Str` is a `Text`'s string. `Int` is a `Number` whose text is an integer that fits `i64`, so `"1.0"` and `"1e2"` give `none`. `Float` is a `Number` as the nearest `f64`, `none` past `f64`'s range; `F32` the nearest `f32`, `none` past `f32`'s. Each gives `none` for any other variant.
- `DomValue` has no `Bool` method, since the variant owns the name: read one with a `match` on `.Bool(b)`.
- A `DomValue` formats as compact JSON, so `{v}` in a `Print` writes it. It fails with `WriteError` on a `Number` whose text is not a JSON number, which only a `DomValue` you built by hand can hold.

## The WTF-8 mode

ECMAScript's `JSON.parse` keeps a `\u` escape of a lone surrogate (U+D800 to U+DFFF) as a code unit of its string, and its `JSON.stringify` writes one back as `\uXXXX`. A `str` cannot hold a lone surrogate, so `ParseDom` refuses one. `ParseDomWtf8(a, text)` is the mode that keeps it: it returns a `DomValueWtf8`, a `DomValue` whose strings and keys are [`wtf8.Wtf8`](text.md#wtf-8-and-lone-surrogates) views.

- A high surrogate escape right before a low one (`"\ud83d\ude00"`) is one scalar, as in `ParseDom`. Any other surrogate escape is kept, in WTF-8: `"\ud800"`, `"\udc00"`, a low before a high, a high before a letter.
- The grammar, the depth limit and the errors are `ParseDom`'s, and a text `ParseDom` accepts gives the same strings. The escape after a lone high surrogate is checked on its own, so `"\ud800\uZZZZ"` is `Syntax` at the second backslash.
- `Get`, `Int`, `Float` and `Str` work as `DomValue`'s. `Get` takes a `str` key, so a key that holds a lone surrogate is found by walking the members. `Str` returns the `Wtf8`; its own `Str` gives a `str` when the string holds no lone surrogate.
- A `DomValueWtf8` formats as compact JSON, each lone surrogate written as `\u` and four lower-case hex digits, so the output is UTF-8 and parses back to the same strings. `WriteWtf8(w, s)` writes one `Wtf8` string the same way.
- The codecs read and write `str` alone: they stay strict.

```mk
// verdict: ok
import std.json

export Main(sys: &System): json.Error|WriteError!void {
    text := "{\"lone\": \"\\ud800x\", \"pair\": \"\\ud83d\\ude00\"}"

    // ParseDom refuses the lone surrogate escape at its backslash.
    _ = json.ParseDom(sys.arena, text) else e {
        try sys.Print("ParseDom: {e}\n", (e))
    }

    // ParseDomWtf8 keeps it: the string is WTF-8, 4 bytes, and not a str.
    v := try json.ParseDomWtf8(sys.arena, text)
    lone := v.Get("lone") else { return }
    s := lone.Str() else { return }
    try sys.Print("lone: {n} bytes, a str: {u}\n", (n: s.Len(), u: s.Str().IsSome()))

    // Format writes the lone surrogate back as an escape, the pair as its scalar.
    try sys.Print("{v}\n", (v: &v))
}
```

```text
$ mk run wtf8.mk
ParseDom: Syntax(offset: 10)
lone: 4 bytes, a str: false
{"lone":"\ud800x","pair":"😀"}
```

## Errors

`json.Error` is every way the readers of `std.json` fail:

| Member | Meaning |
|---|---|
| `Syntax(offset)` | The text is not JSON. `offset` is the first byte that cannot continue it, or the text's length when it ends too soon |
| `Depth(offset)` | Arrays and objects nest deeper than 512, or `max_depth`. `offset` is the opening bracket past the limit |
| `Mismatch(offset)` | A value has the wrong shape for what reads it, or a member is missing. `offset` is the value's first byte (the object's `{` for a missing member), or -1 from `FromDom`, since a `DomValue` keeps no offsets |
| `DuplicateKey(offset)` | A key repeats in one object while `reject_duplicate_keys` is set. `offset` is the repeat's opening quote |
| `TooManyKeys(offset)` | An object has more than `max_keys` keys. `offset` is the opening quote of the first key past the limit |
| `UnknownKey(offset)` | A struct being read meets a key it does not declare while `reject_unknown_keys` is set. `offset` is the key's opening quote |
| `OutOfMemory` | The arena is full |

`json.Error` is open: it may gain members ([errors](README.md#5-errors)).

## Memory and cost

`ParseJson` and `ParseJsonWith` are O(n) in the text, plus O(log k) a key for the keys of an object past the inline store while duplicates are refused. They allocate in `a` only what the result keeps (each string copied, each list) and, while duplicates are refused, the decoded copy of each escaped key and the key sets of objects past the inline store (more than 32 keys open at once, or an escaped key longer than 64 bytes). A struct of numbers and booleans read with the defaults allocates nothing at all.

`ParseDom` and `ParseDomWtf8` are O(n) in the text. Each allocates the lists of arrays and objects and the decoded copy of each escaped string in `a`, and nothing for a string without an escape. `Get` scans an object's members from the end, O(members); `Int`, `Float` and `F32` read the number's text. `FromDom` is O(the tree) and allocates what its result keeps.

`FormatJson`, `DomValue.Format`, `DomValueWtf8.Format`, `WriteStr` and `WriteWtf8` allocate nothing. The codecs run when the program builds.

No reader takes an `Io`, and none is cancelled. `FormatJson` and `DomValue.Format` write through their `Writer`: a cancel or a write failure is `WriteError`, and the writer may then hold part of the JSON.

## Examples

Each program below runs as written with `mk run`.

### Read and write a struct

```mk
// verdict: ok
import std.json

enum Shape {
    Point
    Circle(r: f64)
}

struct Item {
    export name: str
    export count: u32
    export shape: Shape
    export note: ?str
    export tags: List[str]
}

gen json.Codec(Shape)
gen json.Codec(Item)

export Main(sys: &System): json.Error|WriteError!void {
    var tags := List[str].New(sys.arena)
    try tags.Push("red")
    item := Item(name: "dot", count: 3, shape: Shape.Circle(r: 1.5), note: none, tags: tags)

    var out := sys.Stdout()
    try item.FormatJson(mut out) // fields in declaration order, compact
    try sys.Print("\n", ())

    // ParseJson reads the text straight into Item: unknown members are
    // skipped, and a missing ?T member is none.
    back := try Item.ParseJson(
        sys.arena,
        "{\"name\":\"box\",\"count\":7,\"shape\":\"Point\",\"tags\":[],\"extra\":1}",
    )
    try sys.Print(
        "{name} x{count}, note is none: {none}\n",
        (name: back.name, count: back.count, none: back.note.IsNone()),
    )

    // A missing member that is not ?T is Mismatch at the object's '{', and
    // a value out of its field's range is Mismatch at its first byte.
    _ = Item.ParseJson(sys.arena, "{\"name\":\"box\"}") else e {
        try sys.Print("{e}\n", (e))
    }
    _ = Item.ParseJson(sys.arena, "{\"name\":\"box\",\"count\":-1}") else e {
        try sys.Print("{e}\n", (e))
    }
}
```

```text
$ mk run item.mk
{"name":"dot","count":3,"shape":{"Circle":{"r":1.5}},"note":null,"tags":["red"]}
box x7, note is none: true
Mismatch(offset: 0)
Mismatch(offset: 22)
```

- `Shape` has its own `gen` line because `Item` has a `Shape` field.
- `FormatJson` writes `none` as `null`; `ParseJson` reads a missing member and `null` alike as `none`.

### Refuse what a struct does not expect

```mk
// verdict: ok
import std.json

struct Login {
    export user: str
    export admin: ?bool
}

gen json.Codec(Login)

export Main(sys: &System): WriteError!void {
    var opts := json.DecodeOptions.Default()
    opts.max_depth = 8
    opts.max_keys = 16
    opts.reject_duplicate_keys = true
    opts.reject_unknown_keys = true
    texts: [4]str = [
        "{\"user\":\"ann\"}",
        "{\"user\":\"ann\",\"admin\":false,\"admin\":true}",
        "{\"user\":\"ann\",\"\\u0061dmin\":true,\"admin\":false}",
        "{\"user\":\"ann\",\"role\":\"root\"}",
    ]
    for k in 0..4 {
        match Login.ParseJsonWith(sys.arena, texts[k], opts) {
            ok(l) {
                try sys.Print("ok {u}\n", (u: l.user))
            }
            err(e) {
                try sys.Print("{e}\n", (e))
            }
        }
    }
}
```

```text
$ mk run login.mk
ok ann
DuplicateKey(offset: 28)
DuplicateKey(offset: 32)
UnknownKey(offset: 14)
```

- The third text spells `admin` with an escape the first time: keys are compared decoded.

### Read a field by hand

A type the codec cannot describe gets its reader by hand, and a codec struct with a field of that type calls it. `Audience` is a string or a non-empty array of strings:

```mk
// verdict: ok
import std.json

struct Audience {
    export names: List[str]
}

impl json.Decode for Audience {
    DecodeJson(a: &Arena, d: mut json.Decoder): json.Error!Audience from a {
        var names := List[str].New(a)
        kind := try d.Peek()
        at := d.Offset()
        match kind {
            .String {
                try names.Push(try d.ReadStr(a))
                return Audience(names: names)
            }
            .Array {
                var c := try d.BeginArray()
                for {
                    more := try d.NextElem(mut c)
                    if !more {
                        break
                    }
                    try names.Push(try d.ReadStr(a))
                }
                if c.Count() == 0 {
                    fail json.Mismatch(offset: at)
                }
                return Audience(names: names)
            }
            _ {}
        }
        fail d.Mismatched()
    }
}

impl json.Json for Audience {
    FormatJson(&self, w: mut Writer): WriteError!void {
        try w.Str("[")
        var first := true
        for n in &self.names {
            if !first {
                try w.Str(",")
            }
            first = false
            try json.WriteStr(w, *n)
        }
        try w.Str("]")
    }
}

struct Token {
    export sub: str
    export aud: Audience
}

gen json.Codec(Token)

export Main(sys: &System): json.Error|WriteError!void {
    var out := sys.Stdout()
    one := try Token.ParseJson(sys.arena, "{\"sub\":\"u1\",\"aud\":\"api\"}")
    try one.FormatJson(mut out)
    try sys.Print("\n", ())
    two := try Token.ParseJson(sys.arena, "{\"sub\":\"u1\",\"aud\":[\"api\",\"web\"]}")
    try two.FormatJson(mut out)
    try sys.Print("\n", ())
    _ = Token.ParseJson(sys.arena, "{\"sub\":\"u1\",\"aud\":[]}") else e {
        try sys.Print("{e}\n", (e))
    }
}
```

```text
$ mk run token.mk
{"sub":"u1","aud":["api"]}
{"sub":"u1","aud":["api","web"]}
Mismatch(offset: 18)
```

### Walk a value

```mk
// verdict: ok
import std.json

export Main(sys: &System): json.Error|WriteError!void {
    text := "{\"name\": \"mk\", \"stars\": 42, \"tags\": [\"lang\", \"compiler\"], \"public\": true}"
    v := try json.ParseDom(sys.arena, text) // strings without escapes are views of text

    // Get finds a member; Str, Int and Float read a leaf, none for another variant.
    name := v.Get("name") else { return }
    stars := v.Get("stars") else { return }
    try sys.Print(
        "{name} has {stars} stars\n",
        (name: name.Str() else { "?" }, stars: stars.Int() else { 0 }),
    )

    // An Array holds a List of DomValues; DomValue has no Bool method, so match on .Bool.
    tags := v.Get("tags") else { return }
    match tags {
        .Array(items) {
            for t in &items.Items() {
                try sys.Print("tag {t}\n", (t: t.Str() else { "?" }))
            }
        }
        _ {}
    }
    public := v.Get("public") else { return }
    match public {
        .Bool(b) { try sys.Print("public: {b}\n", (b: *b)) }
        _ { try sys.Print("public is not a bool\n", ()) }
    }

    // A DomValue prints as compact JSON.
    try sys.Print("{v}\n", (v: &v))
}
```

```text
$ mk run walk.mk
mk has 42 stars
tag lang
tag compiler
public: true
{"name":"mk","stars":42,"tags":["lang","compiler"],"public":true}
```

- `Get` returns a reference into the tree, `?&DomValue`, so nothing is copied.
- `for t in &items.Items()` walks the list by reference: a `DomValue` is not plain and cannot be copied out.

### Find what is wrong

```mk
// verdict: ok
import std.json

// Check parses text and prints the result or the error. The DomValue may
// hold views of text, so text must live as long as sys's arena: into sys.
Check(sys: &System, text: str into sys): WriteError!void {
    v := json.ParseDom(sys.arena, text) else e {
        try sys.Print("{text}  {e}\n", (text, e))
        return
    }
    try sys.Print("{text}  ok: {v}\n", (text, v: &v))
}

export Main(sys: &System): WriteError!void {
    try Check(sys, "[1, 2,]")                  // no trailing commas
    try Check(sys, "{\"a\": 01}")              // no leading zeros
    try Check(sys, "\"\\ud800\"")              // a lone surrogate escape
    try Check(sys, "[1.50, 1e2, \"\\u00e9\"]") // numbers keep their text
    try Check(sys, "{\"k\": 1, \"k\": 2}")     // duplicates are kept; Get takes the last
}
```

```text
$ mk run check.mk
[1, 2,]  Syntax(offset: 6)
{"a": 01}  Syntax(offset: 7)
"\ud800"  Syntax(offset: 1)
[1.50, 1e2, "\u00e9"]  ok: [1.50,1e2,"é"]
{"k": 1, "k": 2}  ok: {"k":1,"k":2}
```

- The offset is a byte offset into the text: the `]` after the trailing comma, the `1` after the leading zero, the backslash of the escape.
- `1.50` prints as `1.50`: the number's text is kept, not its value.

### Directives for renaming, optional and skipped fields

```mk
// verdict: ok
import std.json

export struct Header {
    /// json: "content-type"
    export content_type: str
    /// json: "cache-control", optional
    export cache_control: ?str
    /// json: skip
    seen_at: int
}

export enum Status {
    /// json: "ok"
    Ok
    /// json: "err"
    Fail(msg: str)
}

gen json.Codec(Header)
gen json.Codec(Status)

export Main(sys: &System): OutOfMemory|WriteError|json.Error!void {
    h := try Header.ParseJson(sys.arena, "{\"content-type\":\"text/plain\",\"seen_at\":99}")
    var out := Text.New(sys.arena)
    var w := out.Writer()
    try h.FormatJson(mut w)
    try sys.Print("{s} {seen}\n", (s: out.Str(), seen: h.seen_at))
    st := try Status.ParseJson(sys.arena, "\"ok\"")
    var sout := Text.New(sys.arena)
    var sw := sout.Writer()
    try st.FormatJson(mut sw)
    try sys.Print("{s}\n", (s: sout.Str()))
}
```

## API

<!-- api:begin -->
Stability: Stable.

### `ArrayCursor`

```
export struct ArrayCursor
```

An array a Decoder is reading, from BeginArray until NextElem gives
false.

### `ArrayCursor.Count`

```
export nosuspend noalloc ArrayCursor.Count(&self): int
```

How many elements NextElem has announced. O(1).

### `ArrayCursor.Open`

```
export nosuspend noalloc ArrayCursor.Open(&self): int
```

The offset of the array's '['. O(1).

### `Codec`

```
export Codec(g: mut Gen, t: Type)
```

Codec writes, for the struct or enum t, `impl json.Json for T` (whose
FormatJson writes T as compact JSON), `impl json.Decode for T` (whose
DecodeJson reads T from a json.Decoder), `T.ParseJson(a, text)` and
`T.ParseJsonWith(a, text, opts)`. Use it as `gen json.Codec(T)`.

Reading takes one pass over the text and builds no DomValue: keys are
matched as slices of the text (decoded only when escaped), unknown
values are skipped without allocating under the default options, and
only the strings T keeps (and its Lists) are allocated, in a, so the
result borrows a alone and the text may end before it. A
struct is an object of its exported fields, in declaration order, keyed
by field name. Reading skips unknown keys, takes the last of duplicate
keys, and fails with Mismatch at the object's '{' on a missing field
that is not ?T; DecodeOptions can refuse unknown keys, duplicate keys,
too many keys and deep nesting instead. A ?T is the value or null, and a
missing key reads as none. str, bool, the integers (read exactly), f32,
f64, []T and List[T] have their JSON forms; a float's negative zero is
written as -0.0, and a NaN or an infinity as null, which reading then
refuses. A field of another struct or enum type uses that type's own
FormatJson and DecodeJson: its own gen line, or a json.Decode impl
written by hand for a shape no codec writes. An enum is tagged by
variant name: a variant with no payload is the string "V", one with a
payload {"V":{fields}}.

E0903 at a field that is not exported or whose type has no JSON form
(char, [N]T, references, json.DomValue), or at a malformed `/// json:`
directive. Runs at compile time; the emitted readers allocate in their
arena, FormatJson nothing.

### `Decode`

```
export interface Decode {
    DecodeJson(a: &Arena, d: mut Decoder): Error!Self from a
}
```

Decode is how a type reads itself from a Decoder: DecodeJson reads one
JSON value at d into a T in a, leaving d just after it. gen json.Codec(T)
implements it, and a type with a JSON shape no codec writes (a string or
an array, say) implements it by hand; a codec type's field of either
kind is read through it, so the two compose. A DecodeJson copies what
it keeps into a, so its result borrows a alone.

### `DecodeOptions`

```
export struct DecodeOptions
```

How a Decoder reads: the limits it enforces and what it refuses.
Default is RFC 8259's reading: any number of keys, a repeated key read
again (the last one wins), unknown keys skipped, MaxDepth levels.

Fields:

- `max_depth: int`: The deepest nesting of arrays and objects read or skipped: past it
  is Depth at the opening bracket. At most MaxDepth: a larger value
  reads as MaxDepth, a negative one as 0.
- `max_keys: int`: The most keys one object may hold, any object at any depth, skipped
  ones included: the key past it is TooManyKeys at its opening quote,
  before the key is read. 0 (or less) is no limit.
- `reject_duplicate_keys: bool`: Refuse an object that holds one key twice, compared after escapes
  are decoded ("ab" is "ab"): DuplicateKey at the second. It
  covers every object read into a struct and every object inside a
  skipped value. The check costs one scan of the keys seen so far up
  to 32 unknown keys (an escaped one up to 64 bytes long), then
  O(log k) per key in a set in the arena.
- `reject_unknown_keys: bool`: Refuse a key that the struct being read does not declare:
  UnknownKey at its opening quote. Objects inside a skipped value have
  no declared keys and are not checked.

### `DecodeOptions.Default`

```
export nosuspend noalloc DecodeOptions.Default(): DecodeOptions
```

The default options: max_depth MaxDepth, no key limit, duplicate and
unknown keys allowed. O(1).

### `Decoder`

```
export view struct Decoder
```

A reader of one JSON text, value by value, with no tree: each read
takes the value at the decoder's position and moves past it. A Decoder
views its text, so the text must outlive it; what the readers copy
lives in the arena they are given.

### `Decoder.BeginArray`

```
export Decoder.BeginArray(mut self): Error!ArrayCursor
```

- Errors: Error (OutOfMemory, Depth(offset: int), DuplicateKey(offset: int), Mismatch(offset: int), Syntax(offset: int), TooManyKeys(offset: int), UnknownKey(offset: int))

Opens the array at the decoder: call NextElem before each element, and
read the element when it gives true. Depth at the '[' past the limit;
Mismatched for any other value. O(whitespace); allocates nothing.

### `Decoder.BeginObject`

```
export Decoder.BeginObject(mut self, a: &Arena): Error!ObjectCursor from a
```

- Flows: The result borrows from a.
- Errors: Error (OutOfMemory, Depth(offset: int), DuplicateKey(offset: int), Mismatch(offset: int), Syntax(offset: int), TooManyKeys(offset: int), UnknownKey(offset: int))

Opens the object at the decoder: read its keys with NextKey until it
gives none, each key's value with a reader. Depth at the '{' past the
limit; Mismatched for any other value. O(whitespace); allocates
nothing.

### `Decoder.End`

```
export Decoder.End(mut self): Syntax!void
```

- Errors: Syntax(offset: int)

Checks that only whitespace follows: the end of a text that held one
value. Syntax at the first other byte. O(whitespace).

### `Decoder.Mismatched`

```
export Decoder.Mismatched(mut self): Error
```

The error for the value at the decoder when it has the wrong kind for
the read: the value is skipped (grammar and depth checked, nothing
else), and the result is its Syntax or Depth when it is not valid JSON,
else Mismatch at its first byte. With the default options the decoder
is then past the value. While keys are checked (reject_duplicate_keys
or max_keys), which this skip does not do, the decoder is back at the
value's first byte: a reader that recovers from the Mismatch must call
SkipValue, which checks them, before it reads on. A reader ends with
`fail d.Mismatched()`. O(value); allocates nothing.

### `Decoder.New`

```
export nosuspend noalloc Decoder.New(text: str): Decoder from text
```

- Flows: The result borrows from text.

A decoder at the start of text with the default options. O(1);
allocates nothing.

### `Decoder.NextElem`

```
export Decoder.NextElem(mut self, c: mut ArrayCursor): Syntax!bool
```

- Errors: Syntax(offset: int)

True when another element of the array c follows, with the ',' before
it read; false, with the ']' read, when the array ends. Syntax at a
missing ',', a trailing comma, or the text's end. O(whitespace).

### `Decoder.NextKey`

```
export Decoder.NextKey(mut self, a: &Arena, o: mut ObjectCursor): Error!?str from a, self.text
```

- Flows: The result borrows from a. The result borrows what self.text refers to; self is free after the call.
- Errors: Error (OutOfMemory, Depth(offset: int), DuplicateKey(offset: int), Mismatch(offset: int), Syntax(offset: int), TooManyKeys(offset: int), UnknownKey(offset: int))

The next key of the object o, with the ':' after it read, so the
decoder is at the key's value; none, with the '}' read, when the object
ends. The key is a view of the text unless it held an escape, which is
decoded into a. Syntax at a missing ',' ':' or '"', a trailing comma, or
the text's end; TooManyKeys past DecodeOptions.max_keys, before the key
is read. Every value must be read (or skipped) before the next call.
O(key); allocates only for an escaped key.

### `Decoder.Offset`

```
export nosuspend noalloc Decoder.Offset(&self): int
```

The byte offset in the text where the next read starts (before any
whitespace). O(1).

### `Decoder.Peek`

```
export Decoder.Peek(mut self): Syntax!Kind
```

- Errors: Syntax(offset: int)

The kind of the next value, by its first byte, after skipping
whitespace; nothing of the value is read. Syntax at a byte no value
starts with, or at the text's end. O(whitespace); allocates nothing.

### `Decoder.ReadBool`

```
export Decoder.ReadBool(mut self): Error!bool
```

- Errors: Error (OutOfMemory, Depth(offset: int), DuplicateKey(offset: int), Mismatch(offset: int), Syntax(offset: int), TooManyKeys(offset: int), UnknownKey(offset: int))

Reads true or false. Mismatched for any other value. O(1).

### `Decoder.ReadF32`

```
export Decoder.ReadF32(mut self): Error!f32
```

- Errors: Error (OutOfMemory, Depth(offset: int), DuplicateKey(offset: int), Mismatch(offset: int), Syntax(offset: int), TooManyKeys(offset: int), UnknownKey(offset: int))

Reads a number as the nearest f32, correctly rounded from the text (as
DomValue.F32); a magnitude past f32's range is Mismatch at its first
byte, with the decoder after it (at it while keys are checked).
Mismatched for any other value. O(digits) almost always; allocates
nothing.

### `Decoder.ReadF64`

```
export Decoder.ReadF64(mut self): Error!f64
```

- Errors: Error (OutOfMemory, Depth(offset: int), DuplicateKey(offset: int), Mismatch(offset: int), Syntax(offset: int), TooManyKeys(offset: int), UnknownKey(offset: int))

Reads a number as the nearest f64, correctly rounded; a magnitude past
f64's range is Mismatch at its first byte, with the decoder after it (at
it while keys are checked). Mismatched for any other value. O(digits);
allocates nothing.

### `Decoder.ReadI64`

```
export Decoder.ReadI64(mut self): Error!i64
```

- Errors: Error (OutOfMemory, Depth(offset: int), DuplicateKey(offset: int), Mismatch(offset: int), Syntax(offset: int), TooManyKeys(offset: int), UnknownKey(offset: int))

Reads an i64 exactly, as ReadIntRange over all of i64. O(digits).

### `Decoder.ReadIntRange`

```
export Decoder.ReadIntRange(mut self, lo: i64, hi: i64): Error!i64
```

- Errors: Error (OutOfMemory, Depth(offset: int), DuplicateKey(offset: int), Mismatch(offset: int), Syntax(offset: int), TooManyKeys(offset: int), UnknownKey(offset: int))

Reads an integer in lo..=hi exactly: a number with a fraction or an
exponent ("1.0", "1e2"), or out of the range, is Mismatch at its first
byte, with the decoder after it (at it while keys are checked, as
Mismatched leaves it). A number ends where the JSON grammar ends it, so
"01" reads 0 and leaves the decoder at the "1", which the next read (or
End) refuses with Syntax; a text that is no number at all ("+1", "1.")
is Syntax here. Mismatched for any other value. O(digits); allocates
nothing.

### `Decoder.ReadNull`

```
export Decoder.ReadNull(mut self): Error!void
```

- Errors: Error (OutOfMemory, Depth(offset: int), DuplicateKey(offset: int), Mismatch(offset: int), Syntax(offset: int), TooManyKeys(offset: int), UnknownKey(offset: int))

Reads null. Mismatched for any other value. O(1).

### `Decoder.ReadNumber`

```
export Decoder.ReadNumber(mut self): Error!str from self.text
```

- Flows: The result borrows what self.text refers to; self is free after the call.
- Errors: Error (OutOfMemory, Depth(offset: int), DuplicateKey(offset: int), Mismatch(offset: int), Syntax(offset: int), TooManyKeys(offset: int), UnknownKey(offset: int))

Reads a number's text as it is written, a view of the decoder's text,
for a reader that keeps the precision (a big integer, a decimal).
Mismatched for any other value. O(digits); allocates nothing.

### `Decoder.ReadStr`

```
export Decoder.ReadStr(mut self, a: &Arena): Error!str from a
```

- Flows: The result borrows from a.
- Errors: Error (OutOfMemory, Depth(offset: int), DuplicateKey(offset: int), Mismatch(offset: int), Syntax(offset: int), TooManyKeys(offset: int), UnknownKey(offset: int))

Reads a string into a: one exact allocation, the text's bytes copied or
its escapes decoded, so the result borrows a alone. An escape of a lone
surrogate is Syntax at its backslash, as in ParseDom. Mismatched for
any other value. O(string); allocates the string in a.

### `Decoder.ReadStrBorrowed`

```
export Decoder.ReadStrBorrowed(mut self, a: &Arena): Error!str from a, self.text
```

- Flows: The result borrows from a. The result borrows what self.text refers to; self is free after the call.
- Errors: Error (OutOfMemory, Depth(offset: int), DuplicateKey(offset: int), Mismatch(offset: int), Syntax(offset: int), TooManyKeys(offset: int), UnknownKey(offset: int))

Reads a string without copying it when it holds no escape: then the
result is a view of the decoder's text; one with an escape is decoded
into a. Errors as ReadStr. O(string); allocates only for an escaped
string.

### `Decoder.ReadU64`

```
export Decoder.ReadU64(mut self): Error!u64
```

- Errors: Error (OutOfMemory, Depth(offset: int), DuplicateKey(offset: int), Mismatch(offset: int), Syntax(offset: int), TooManyKeys(offset: int), UnknownKey(offset: int))

Reads a u64 exactly, as ReadUintRange over all of u64. O(digits).

### `Decoder.ReadUintRange`

```
export Decoder.ReadUintRange(mut self, hi: u64): Error!u64
```

- Errors: Error (OutOfMemory, Depth(offset: int), DuplicateKey(offset: int), Mismatch(offset: int), Syntax(offset: int), TooManyKeys(offset: int), UnknownKey(offset: int))

Reads an unsigned integer at most hi exactly: a minus sign (even "-0"),
a fraction, an exponent or a value past hi is Mismatch at the number's
first byte, with the decoder after it (at it while keys are checked).
Text past a number's grammar is ReadIntRange's: "01" reads 0, "+1" is
Syntax. Mismatched for any other value. O(digits); allocates nothing.

### `Decoder.Repeated`

```
export Decoder.Repeated(&self, o: &ObjectCursor): DuplicateKey!void
```

- Errors: DuplicateKey(offset: int)

What a reader does on a key of o it has read before: DuplicateKey at the
key's opening quote while duplicate keys are refused, else nothing (the
reader then reads the value again, and the last one wins). O(1).

### `Decoder.SkipUnknown`

```
export Decoder.SkipUnknown(mut self, a: &Arena into o, o: mut ObjectCursor, key: str): Error!void
```

- Errors: Error (OutOfMemory, Depth(offset: int), DuplicateKey(offset: int), Mismatch(offset: int), Syntax(offset: int), TooManyKeys(offset: int), UnknownKey(offset: int))

Skips the value of a key the reader does not declare: UnknownKey at the
key while unknown keys are refused, DuplicateKey at it when it repeats
an unknown key of o while duplicates are refused, then SkipValue. key
is what NextKey gave. O(value); allocates only as SkipValue and the
duplicate check do.

### `Decoder.SkipValue`

```
export Decoder.SkipValue(mut self, a: &Arena): Error!void
```

- Errors: Error (OutOfMemory, Depth(offset: int), DuplicateKey(offset: int), Mismatch(offset: int), Syntax(offset: int), TooManyKeys(offset: int), UnknownKey(offset: int))

Skips the value at the decoder: its grammar and the depth limit are
checked and every object inside it observes max_keys. Counting keys
allocates nothing even when a key contains escapes. Rejecting duplicate
keys also compares decoded names and may allocate key storage in a.
O(value) without duplicate checks, with O(log k) set operations per
key past the inline duplicate-check budget.

### `Decoder.TryNull`

```
export Decoder.TryNull(mut self): Syntax!bool
```

- Errors: Syntax(offset: int)

Reads null and gives true when the next value is null; gives false and
reads nothing of any other value. Syntax when the text has "n" there but
not "null". O(1).

### `Decoder.With`

```
export nosuspend noalloc Decoder.With(text: str, opts: DecodeOptions): Decoder from text
```

- Flows: The result borrows from text.

A decoder at the start of text with opts. O(1); allocates nothing.

### `Depth`

```
export error Depth(offset: int)
```

The text nests arrays and objects deeper than the limit (MaxDepth, or
DecodeOptions.max_depth); offset is the opening bracket past it.

### `DomCodec`

```
export DomCodec(g: mut Gen, t: Type)
```

DomCodec writes, for the struct or enum t, `T.FromDom(a, v)`, which
reads T from a json.DomValue tree, for a program that already holds one
(a document read with json.ParseDom, part of it typed). Use it as `gen
json.DomCodec(T)`, beside `gen json.Codec(T)`; a field of another struct
or enum type needs that type's FromDom too.

FromDom reads every type as DecodeJson does, so a text that ParseDom
accepts reads to the same T through FromDom as through T.ParseJson, or
fails the same way, with Mismatch at offset -1 (a DomValue keeps no
offsets). Duplicate members: the last one wins. E0903 as Codec. Runs at
compile time; the emitted FromDom copies every string it keeps into a,
so its result borrows a alone and the DomValue may end before it.

### `DomMember`

```
export struct DomMember
```

One member of an Object: its key and its value.

Fields:

- `key: str`: The member's key.
- `value: DomValue`: The member's value.

### `DomMemberWtf8`

```
export struct DomMemberWtf8
```

One member of a DomValueWtf8 Object: its key and its value.

Fields:

- `key: wtf8.Wtf8`: The member's key; it may hold lone surrogates.
- `value: DomValueWtf8`: The member's value.

### `DomValue`

```
export enum DomValue
```

A JSON value, a tree in the caller's arena. Number keeps its text, and
Text is a view of the parsed text unless the string held an escape. A
DomValue formats as compact JSON, so `{v}` in a Print writes it; a
Number whose text is not a JSON number fails with WriteError.

Variants:

- `Null`: null.
- `Bool(b: bool)`: true or false.
- `Number(text: str)`: A number, kept as its text.
- `Text(s: str)`: A string, its escapes decoded.
- `Array(items: List[DomValue])`: An array of values.
- `Object(members: List[DomMember])`: An object's members.

### `DomValue.F32`

```
export DomValue.F32(&self): ?f32
```

F32 is a Number's value as the nearest f32, correctly rounded from the
text itself (not from the nearest f64, which would round twice); a
magnitude past f32's range gives none. None for any other variant.
O(text) almost always; allocates nothing.

### `DomValue.Float`

```
export DomValue.Float(&self): ?f64
```

Float is a Number's value as the nearest f64, correctly rounded; a
magnitude past f64's range gives none, a total underflow a zero with the
sign. None for any other variant. O(text); allocates nothing.

### `DomValue.Get`

```
export DomValue.Get(&self, key: str): ?&DomValue
```

- Flows: The result borrows from self.

Get is the value of the last member named key, when self is an Object;
none when there is no such member or self is not an Object. RFC 8259
leaves duplicate names to the reader; here the last one wins.
O(members), a scan from the end; allocates nothing.

### `DomValue.Int`

```
export DomValue.Int(&self): ?i64
```

Int is a Number whose text is an integer (no fraction or exponent) that
fits i64: "1.0" and "1e2" give none. None for any other variant.
O(text); allocates nothing.

### `DomValue.Str`

```
export DomValue.Str(&self): ?str
```

- Flows: The result borrows from self.

Str is a Text's string, a view of the parsed text or of the arena; none
for any other variant. O(1); allocates nothing.

### `DomValueWtf8`

```
export enum DomValueWtf8
```

A JSON value parsed in the WTF-8 mode, a tree in the caller's arena: as
DomValue, but a string or a key is a Wtf8 view, which may hold lone
surrogates. A DomValueWtf8 formats as compact JSON with each lone surrogate
written as a \uXXXX escape; a Number whose text is not a JSON number
fails with WriteError.

Variants:

- `Null`: null.
- `Bool(b: bool)`: true or false.
- `Number(text: str)`: A number, kept as its text.
- `Text(s: wtf8.Wtf8)`: A string, its escapes decoded; it may hold lone surrogates.
- `Array(items: List[DomValueWtf8])`: An array of values.
- `Object(members: List[DomMemberWtf8])`: An object's members.

### `DomValueWtf8.Float`

```
export DomValueWtf8.Float(&self): ?f64
```

Float is a Number's value as the nearest f64, as DomValue.Float. None for
any other variant. O(text); allocates nothing.

### `DomValueWtf8.Get`

```
export DomValueWtf8.Get(&self, key: str): ?&DomValueWtf8
```

- Flows: The result borrows from self.

Get is the value of the last member whose key is key, when self is an
Object; none when there is no such member or self is not an Object. A
key holding a lone surrogate is no str, so only a walk of the members
finds it. O(members), a scan from the end; allocates nothing.

### `DomValueWtf8.Int`

```
export DomValueWtf8.Int(&self): ?i64
```

Int is a Number whose text is an integer (no fraction or exponent) that
fits i64, as DomValue.Int. None for any other variant. O(text); allocates
nothing.

### `DomValueWtf8.Str`

```
export DomValueWtf8.Str(&self): ?wtf8.Wtf8
```

- Flows: The result borrows from self.

Str is a Text's string, a view of the parsed text or of the arena; none
for any other variant. Wtf8.Str gives it as a str when it holds no lone
surrogate. O(1); allocates nothing.

### `DuplicateKey`

```
export error DuplicateKey(offset: int)
```

An object holds one key twice while DecodeOptions.reject_duplicate_keys
is set; offset is the opening quote of the second.

### `Error`

```
export open type Error = Syntax | Mismatch | Depth | DuplicateKey | TooManyKeys | UnknownKey | OutOfMemory
```

Every way the readers of std.json fail. They take a str, which is valid
UTF-8, so the set has no Utf8Error; every reader but ParseDomWtf8
refuses an escape that decodes to a lone surrogate with Syntax at the
escape, and ParseDomWtf8 keeps it.

### `Json`

```
export interface Json {
    FormatJson(&self, w: mut Writer): WriteError!void
}
```

Json is what gen json.Codec(T) implements: FormatJson writes T as compact
JSON, so generic code can encode any codec type.

### `Kind`

```
export enum Kind
```

The kind of a JSON value, by its first byte (Peek).

Variants:

- `Null`: null.
- `Bool`: true or false.
- `Number`: A number.
- `String`: A string.
- `Array`: An array.
- `Object`: An object.

### `MaxDepth`

```
export const MaxDepth = 512
```

The deepest nesting of arrays and objects ParseDom accepts, and the
default and the ceiling of DecodeOptions.max_depth.

### `Mismatch`

```
export error Mismatch(offset: int)
```

A value does not have the shape the reader asks for: a string where an
integer is read, an integer out of the type's range, a missing field.
Offset is the first byte of that value in the text (of the object, for a
missing field), or -1 from FromDom, since a DomValue keeps no offsets.

### `ObjectCursor`

```
export view struct ObjectCursor
```

An object a Decoder is reading, from BeginObject until NextKey gives
none: where it opened, how many keys it has had, where its last key's
quotes are, and, while duplicate keys are refused, the unknown keys
SkipUnknown has seen in it.

### `ObjectCursor.Count`

```
export nosuspend noalloc ObjectCursor.Count(&self): int
```

How many keys NextKey has given. O(1).

### `ObjectCursor.Key`

```
export ObjectCursor.Key(&self): int
```

The offset of the opening quote of the key NextKey gave last. O(1).

### `ObjectCursor.Open`

```
export nosuspend noalloc ObjectCursor.Open(&self): int
```

The offset of the object's '{'. O(1).

### `ParseDom`

```
export ParseDom(a: &Arena, text: str into a): Error!DomValue from a, text
```

- Flows: The result borrows from a and text.
- Errors: Error (OutOfMemory, Depth(offset: int), DuplicateKey(offset: int), Mismatch(offset: int), Syntax(offset: int), TooManyKeys(offset: int), UnknownKey(offset: int))

Parses RFC 8259 text into a DomValue tree in a. To read JSON into a
type known at compile time, use gen json.Codec(T) and T.ParseJson, or a
Decoder, which build no tree. The grammar is exact: no
comments, no trailing commas, no leading zeros, no + sign, no bare
control characters in a string. Fails with Syntax at the first byte that
cannot continue the text, Depth past 512 levels of nesting, OutOfMemory
from a. O(text); allocates the List buffers of arrays and objects and
the decoded copy of each escaped string in a, nothing for a string
without an escape. A string without an escape is a view of text, so text
is stored into a.

Each level of nesting is a recursive call. A dev build's frames are
larger, so on a task's default stack a dev build reaches the stack limit
(a panic) before 512 levels, while a release build fails with Depth
(measured in a dev-built server on x86-64 Windows: 400 levels parse, a
512-deep body panics).
Parse untrusted text in a release build, or bound its depth first.

### `ParseDomWtf8`

```
export ParseDomWtf8(a: &Arena, text: str into a): Error!DomValueWtf8 from a, text
```

- Flows: The result borrows from a and text.
- Errors: Error (OutOfMemory, Depth(offset: int), DuplicateKey(offset: int), Mismatch(offset: int), Syntax(offset: int), TooManyKeys(offset: int), UnknownKey(offset: int))

Parses RFC 8259 text into a DomValueWtf8 in a, the WTF-8 mode of ParseDom: a
\u escape of a surrogate that is not the high half of a high-low pair of
escapes is kept as that lone surrogate, in WTF-8, as ECMAScript's
JSON.parse keeps it. Everything else is ParseDom's: the same grammar, Syntax
at the first byte that cannot continue the text, Depth past 512 levels
of nesting, OutOfMemory from a, and a string without an escape a view of
text. A text ParseDom accepts parses to the same strings here. O(text);
allocates the List buffers of arrays and objects and the decoded copy of
each escaped string in a.

Each level of nesting is a recursive call, as in ParseDom: parse untrusted
text in a release build, or bound its depth first.

### `Syntax`

```
export error Syntax(offset: int)
```

The text is not RFC 8259 JSON; offset is the first byte that cannot
continue it (the text's length when it ends too soon).

### `TooManyKeys`

```
export error TooManyKeys(offset: int)
```

An object holds more keys than DecodeOptions.max_keys; offset is the
opening quote of the first key past the limit.

### `UnknownKey`

```
export error UnknownKey(offset: int)
```

An object being read into a struct holds a key the struct does not
declare while DecodeOptions.reject_unknown_keys is set; offset is the
key's opening quote.

### `WriteStr`

```
export WriteStr(w: mut Writer, s: str): WriteError!void
```

- Errors: WriteError

WriteStr writes s as a JSON string, quotes included, straight to w: '"'
and '\' with a backslash, the control characters below 0x20 as \b \f
\n \r \t or \u00XX, and everything else as is. gen json.Codec writes
its str fields with it. O(s.Len()); allocates nothing.

### `WriteWtf8`

```
export WriteWtf8(w: mut Writer, s: wtf8.Wtf8): WriteError!void
```

- Errors: WriteError

WriteWtf8 writes s as a JSON string, quotes included: each lone
surrogate as \u and four lower-case hex digits, '"' and '\' with a
backslash, the control characters below 0x20 as \b \f \n \r \t or
\u00XX, and everything else as is, so the output is UTF-8. O(s.Len());
allocates nothing.

<!-- api:end -->
