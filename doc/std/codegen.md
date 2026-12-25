# std.codegen

`std.codegen` provides string naming helpers and `///` doc-directive parsing for compile-time generators (and any code that generates Mk identifiers). It exposes `Snake`, `Pascal`, `IsKeyword`, `SafeIdent`, and `Directive`. Named `codegen` because `gen` is a keyword.

Read the [library guide](README.md) first, and [compile-time reflection](../reference.md#11-compile-time) for `Type`, `Field`, `Variant`, `Method`, and `///` comments.

```mk
// verdict: parse
import std.codegen
```

## Contents

- [The main pieces](#the-main-pieces)
- [Case conversion and keyword escaping](#case-conversion-and-keyword-escaping)
- [Structured doc directives](#structured-doc-directives)
- [Memory and errors](#memory-and-errors)
- [Example](#example)
- [API](#api)

## The main pieces

| Helper | Purpose |
|---|---|
| `codegen.Snake(a, name)` | Convert `CamelCase` or `PascalCase` names (preserving acronyms like `HTTPGet`) to `snake_case` |
| `codegen.Pascal(a, name)` | Convert `snake_case` names to `PascalCase` |
| `codegen.IsKeyword(w)` | Report whether `w` is a reserved Mk keyword |
| `codegen.SafeIdent(a, name)` | Append `_` when `name` is a keyword, else duplicate into `a` |
| `codegen.Directive(doc, key)` | Extract the payload after `key:` from a `///` doc comment |

## Case conversion and keyword escaping

`Snake` inserts `_` before a capital letter that follows a lowercase letter, or before the last capital of an acronym followed by a lowercase letter: `ReadAt` becomes `"read_at"`, `HTTPGet` becomes `"http_get"`, and `ID` becomes `"id"`. Letters after ASCII are copied unchanged, and empty names return `""`.

`Pascal` capitalizes the first ASCII lowercase letter of `name` and each byte following `_` (dropping `_` separators), leaving other bytes as written: `http_get` becomes `"HttpGet"`.

`IsKeyword` returns `true` for every reserved word recognized by the Mk lexer (`import`, `export`, `gen`, `struct`, `type`, `var`, `const`, and all other keywords) and `false` for everything else. `SafeIdent` appends `_` if `IsKeyword(name)` is true, so generated struct fields, parameters, or locals never collide with language keywords.

## Structured doc directives

Generators inspect `///` doc comments from `Type.Doc()`, `Field.Doc()`, `Variant.Doc()`, and `Method.Doc()`, and interpret per-generator directives with `codegen.Directive(doc, key)`:

- `Directive` checks each line of `doc` for `<key>:` (ignoring leading horizontal spaces or tabs).
- When found, the remainder of that line is returned, trimmed of leading and trailing spaces or tabs (`?str` borrowing from `doc`). If multiple lines match, the first matching line is returned.
- A line such as `/// json: "content-type", optional` matches `"json"` and returns `some("\"content-type\", optional")`.
- Prefix matches are ignored: a key `"json"` does not match a line starting with `json_name:`.
- Returns `none` when no line carries `<key>:`.

Because `Directive` slices directly into `doc`, it allocates nothing.

## Memory and errors

`Snake`, `Pascal`, and `SafeIdent` allocate their returned `str` in the caller's arena `a` and fail only with `OutOfMemory`. `IsKeyword` and `Directive` allocate nothing and cannot fail.

## Example

```mk
// verdict: ok
import std.codegen

export Main(sys: &System): OutOfMemory|WriteError!void {
    s := try codegen.Snake(sys.arena, "HTTPServer")
    p := try codegen.Pascal(sys.arena, "http_server")
    id := try codegen.SafeIdent(sys.arena, "type")
    doc := "Human comment.\njson: \"user_id\", optional\n"
    match codegen.Directive(doc, "json") {
        some(dir) {
            try sys.Print("{s} {p} {id} [{dir}]\n")
        }
        none {}
    }
}
```

## API

<!-- api:begin -->
Stability: Stable.

### `Directive`

```
export Directive(doc: str, key: str): ?str from doc
```

- Flows: The result borrows from doc.

Finds the first line of `doc` whose trimmed content begins with `key:` and
returns the trimmed remainder after `:` as a view of `doc`, or `none`.
O(doc.Len()); allocates nothing.

### `IsKeyword`

```
export IsKeyword(w: str): bool
```

Reports whether `w` is an Mk keyword or contextual keyword (`from`,
`into`, `ends`, `fuel`, `packed`, `self`, `result`, `fields`).

### `Pascal`

```
export Pascal(a: &Arena, name: str): OutOfMemory!str from a
```

- Flows: The result borrows from a.
- Errors: OutOfMemory

Converts a `snake_case` or `kebab-case` name to `PascalCase` in arena `a`
(`http_server` -> `HttpServer`, `content-type` -> `ContentType`). O(n) in
`name.Len()`.

### `SafeIdent`

```
export SafeIdent(a: &Arena, name: str): OutOfMemory!str from a
```

- Flows: The result borrows from a.
- Errors: OutOfMemory

Returns a valid non-keyword Mk identifier derived from `name` in arena
`a`: replaces non-identifier bytes with `_`, prefixes `_` if `name` starts
with a digit, turns `""` or `"_"` into `"__"`, and appends `_` when the
result is a keyword. O(n) in `name.Len()`.

### `Snake`

```
export Snake(a: &Arena, name: str): OutOfMemory!str from a
```

- Flows: The result borrows from a.
- Errors: OutOfMemory

Converts an identifier or name to snake_case in arena `a` (`HTTPServer`
-> `http_server`, `UserID` -> `user_id`, `content-type` -> `content_type`).
O(n) in `name.Len()`.

<!-- api:end -->
