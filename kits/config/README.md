# config

Typed settings from explicit defaults, TOML files, environment variables and command line arguments.

Install with `mk install --kit config` or declare
`pkg.Dep(name: "config", kit: "config")`. Both modules use safe Mk. The
reader takes an `Io`, so it works with a simulated file system. Parsing
a string and resolving settings never read the process environment,
arguments or a file.

## Resolve a schema

```mk
import config
import config.toml

export struct Server {
    /// config: nonempty
    export name: str
    /// config: range 1 64
    export workers: int
    /// config: oneof info debug warn
    export level: str
    export enabled: bool
    export backup: ?str
    export factor: f64
}

gen config.Settings(Server)

export Resolve(a: &Arena, file: toml.Value, env: ?str, flag: ?int): config.Error!Server from a {
    environment := [config.Bind.Text("workers", env)]
    arguments := [config.Bind.Int("workers", flag)]
    layers := config.Layers(
        file: some(file),
        environment: &environment,
        arguments: &arguments,
        unknown: config.Unknown.Reject,
    )
    defaults := Server(
        name: "local",
        workers: 2,
        level: "info",
        enabled: true,
        backup: none,
        factor: 1.0,
    )
    return try Server.Resolve(a, &layers, &defaults)
}
```

Call `Resolve` with a table from `toml.Parse(a, text, toml.Limits.Default())`
or `config.Read(a, sys.io, path, limits)`. For example, the following table
supplies a name, a worker count and a boolean.

```toml
name = "north"
workers = 4
enabled = false
```

Passing `some("8")` and `some(2)` for the environment and argument produces
two workers. Passing `none` as the argument produces eight. An explicit
empty string, false or zero always counts as present. To read a section,
pass the result of `root.Get("server")` as `layers.file`. With no file,
start with `config.Layers.Empty()`.

### Generation and validation

`gen config.Settings(T)` emits `T.Resolve` and `T.SettingName`. Export
the schema's fields. Match the exact field spelling in TOML and bind only
the environment and command line names your application supports. Textual
overrides use whole-string decimal integers, `str.ParseFloat` or the
literal words `true` and `false`. A file value must have the declared type.
An integer never silently becomes a float. Use `str` for money and convert
it with `std.decimal`.

| Field type, including its optional form | Supported constraint lines |
|---|---|
| `int` | `/// config: range MIN MAX` inclusive |
| `str` | `/// config: nonempty`, `/// config: oneof WORD1 WORD2` |
| `bool`, `f64` | Use a separate application check for domain-specific constraints. |
| All fields | `/// config: required` requires a value from outside the defaults. |

Use a separate line for each constraint. The resolver first checks file
keys, then environment and argument names. It rejects duplicate active
bindings within a layer. Set `unknown` to `config.Unknown.Ignore` to
allow other keys. Parsing still validates the entire TOML document.
Only the highest-priority value is converted and checked, including a
selected default. Absent optionals stay absent. Result strings are copied
into the supplied arena and survive a reset of the input arena.

For small dynamic schemas call `layers.Check` with the allowed names,
then `layers.Pick(name, field)` and the setting's `String`, `Int`, `Bool`
or `Float` method. `Pick` scans the small override lists and immediate
table members. Resolving F fields over N members and B explicit bindings
costs O(F × (N + B) + B²) key comparisons plus conversion and copying.

### Diagnostics

A `toml.Invalid` contains a problem, one-based line and byte column and
a zero-based byte offset. A `config.Invalid` contains the problem, source,
field index, source index and any file position. Call
`Server.SettingName(field)` to map a declaration index to its name.
Unknown fields have index -1 in the schema. Use `layers.Origin("workers")`
for a single field or `layers.WriteSources(mut out, Server.SettingName)`
for a report. The report never prints values.

## TOML and storage

The [TOML 1.0](https://toml.io/en/v1.0.0) reader supports dotted and
quoted keys, all four string forms, arrays, inline tables, tables and
arrays of tables. A `toml.Value` is an immutable view. Read `Kind`, `Len`,
`Name`, `Position` and `KeyPosition` or iterate over `Children()`. `Get`
takes one literal key and scans that table's children. Typed getters
return `none` on a different kind. Signed integers must fit 64 bits.
Float literals use Mk's binary64 conversion. Explicit infinities and NaNs
are accepted. Date and time values keep their original spelling and
precision. Calendar days use `std.time.CivilDate`. Seconds range from 00
to 59. Time zones are never inferred.

The default limits are 1 MiB, 16,384 non-root nodes and depth 32.
Choose limits per application. The maximum depth is 64. The file reader
probes one byte past the byte limit, checks UTF-8 and abandons the handle
on error. The parse arena retains a node list, sibling links, a member
index and decoded strings. Parsing copies the input values. Reading a
file also retains its input buffer. For a strict byte budget, use an arena
backed by `std.mem.Fixed`. Discard the arena after a failed load or reset
it when the document is no longer needed.

From a checkout, run `mk test --strict --run Config kits/config` and
`mk test --strict --run Config tests/programs/kit_config` with `MK_KITS`
pointing at the checkout's `kits`. The second command exercises a generated
schema in a separate package. `fuzz_config_toml` checks locations, tree
shape and equivalence after appending a comment.
