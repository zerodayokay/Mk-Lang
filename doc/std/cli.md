# std.cli

`std.cli` turns a struct into a command-line parser. You declare the options as exported fields and write `gen cli.Args(T)`. The compiler then writes `T.Parse`, which reads the arguments into a `T`, and `T.Usage`, which prints the help from the fields' `///` comments. Reach for it for the flags and options of a tool; for a single argument, read `sys.args` directly.

Read the [standard library guide](README.md) first, and the [Parse command-line options](../cookbook.md#parse-command-line-options) recipe for the shortest complete program.

```mk
// verdict: parse
import std.cli
```

## Contents

- [The main pieces](#the-main-pieces)
- [Fields and options](#fields-and-options)
- [Parsing rules](#parsing-rules)
- [Help](#help)
- [Subcommands and option rules](#subcommands-and-option-rules)
- [Errors](#errors)
- [Memory and cost](#memory-and-cost)
- [Examples](#examples): [parse a command line](#parse-a-command-line), [print help](#print-help), [explain an error](#explain-an-error)
- [API](#api)

## The main pieces

| Task | Use |
|---|---|
| Declare the options | A struct with exported fields, one per option, each with a `///` comment |
| Write the parser | `gen cli.Args(T)` |
| Parse the arguments | `T.Parse(a, args)`, usually with `sys.args[1..]` |
| Print the help | `T.Usage(w)` |
| Handle a bad command line | `cli.Error`: `Unknown`, `Invalid`, `Missing`, `OutOfMemory` |

`gen cli.Args(T)` emits two functions next to `T`:

```text
T.Parse(a: &Arena, args: []str): cli.Error!T from a, args
T.Usage(w: mut Writer): WriteError!void
```

## Fields and options

Each exported field of `T` is one argument. Its type says which kind:

| Field type | Argument | Given as |
|---|---|---|
| `bool` | A flag, false unless given | `--name`, `--name=true`, `--name=false` |
| `int`, `str` | A required option | `--name V` or `--name=V` |
| `?int`, `?str` | An optional option, `none` unless given | `--name V` or `--name=V` |
| `[]str` | The positional arguments (at most one such field) | anything not an option |

The option's name is the field's, with `_` written `-`: the field `dry_run` is `--dry-run`. Every field of `T` must be exported, since `Parse` builds the whole `T`. A field that is not exported, or has any other type, is an `E0903` error at that field.

## Parsing rules

- An argument that does not start with `-`, and `-` alone, is a positional.
- `--` ends the options: every argument after it is a positional.
- There are no short options, so `-x` is `Unknown`.
- An option that takes a value takes the next argument, whatever it is: in `--name --jobs`, the name is `"--jobs"`.
- When an option is given more than once, the last one wins.
- `Parse` stops at the first error.

## Help

`T.Usage` writes an `Options:` list for the flags and options and an `Arguments:` list for the positionals, and leaves out a list that would be empty. Each line shows the option, `<int>` or `<str>` for one that takes a value, and the field's `///` text; a required option ends with `(required)`. Write the help as full sentences in the fields' comments.

When `T` has a field `help: bool` and the arguments set it, `Parse` skips the checks for required options. It returns a `T` with `help` true and `0` or `""` in every required option that was not given. So `tool --help` reaches your `Usage` call even without the required options. `Unknown` and `Invalid` still fail.

## Subcommands and option rules

Use `gen cli.Options` when one program has several commands or the values need more than a type check. The generator takes the struct and an imported constant. Put the following in `src/flags/flags.mk`. An imported table lets Mk check the rules before the parser's module is complete.

```mk
// verdict: ok
import std.cli

export const Rules: []cli.Option = [
    cli.Option(field: "action", command: true, choices: some(["list", "show"]), ..zero),
    cli.Option(field: "limit", short: b'n', min: some(1), max: some(100),
        env: some("ROWS"), fallback: some("20"), ..zero),
    cli.Option(field: "tag", short: b't', ..zero),
    cli.Option(field: "quiet", group: some("detail"), ..zero),
    cli.Option(field: "verbose", group: some("detail"), ..zero),
]
```

In `src/main/main.mk`, call `Parse` for arguments alone or pass the environment entries you choose to `ParseEnv`. A binding is a pair of strings. Neither call reads the process environment. A command like `rows list -n 3 --tag=old -t new -- --file` selects `list`, keeps both tags in order and leaves `--file` as a path.

```mk
// verdict: parse
import std.cli
import src.flags

struct Args {
    export action: str
    /// Maximum number of rows.
    export limit: int
    export tag: []str
    export quiet: bool
    export verbose: bool
    export paths: []str
    export help: bool
}

gen cli.Options(Args, flags.Rules)

export Main(sys: &System): cli.UsageError|OutOfMemory|WriteError!void {
    a := sys.arena
    argv := sys.args[1..]
    rows := sys.Env("ROWS")
    bindings := [(name: "ROWS", value: rows else { "" })]
    count := if rows.IsNone() { 0 } else { 1 }
    args := try Args.ParseEnv(a, argv, bindings[..count])
    if args.help {
        var out := sys.Stdout()
        try Args.Usage(mut out)
        try out.Flush()
        return
    }
    try sys.Print("{action} up to {n} rows\n", (action: args.action, n: args.limit))
}
```

The rule table names fields by their Mk spelling. A field such as `dry_run` still accepts `--dry-run`. Only supply the settings the field needs. A duplicate field or short name, an incompatible constraint or a default outside the allowed values fails generation with E0903.

| Setting | Behavior |
|---|---|
| `short` | An ASCII letter. Use `-n 3` or `-n=3`. No clusters or attached values. When no alias is declared, a single-dash name is positional. Otherwise an unknown short name fails. A lone `-` is always positional. |
| `command` and `choices` | The first positional word selects a command. A `str` command is required. A `?str` command leaves an unrecognized word for the positional list. Options can appear on either side. All commands share the same option fields. |
| `min`, `max`, `choices` | Bounds on integers are inclusive. String choices match exactly. Each occurrence is checked, including a value that a later occurrence would replace. |
| `env`, `fallback` | An explicit value wins, then the last matching environment binding, then the declared default. A missing required option can come from the environment. A shadowed binding is never parsed. |
| `group` | At most one distinct field from this group may appear on the command line. Repeating that field is allowed. Presence counts even for `--quiet=false`. Defaults and environment entries do not count as occurrences. |

Use `[]int` for repeated numbers. An `[]str` with a rule collects repeated strings. An `[]str` without one collects positionals. Repeated options take their values from arguments only. The result borrows scalar strings and a contiguous run of positionals. Repeated string options and positionals interrupted by options copy the strings into the supplied arena. Free or reset the arena after the result's last use, including after a failed parse.

`UsageError` identifies the field and the option and value positions. For `-n bad`, the option is at 0 and the bad value at 1. For `-n=bad`, both are at 0. An invalid binding carries its index in the supplied environment slice. The zero-based field index comes from declaration order.

`Args.Completions` writes a word per line for shell completion. It includes command names and both spellings of options. It omits values, paths and help text. In Bash, `complete -W "$(fm --completions)" fm` uses the names from the file manager's parser. Run `fm --options` for its generated help.

## Errors

`T.Parse` fails with a member of `cli.Error`:

| Member | When |
|---|---|
| `Unknown(arg)` | `args[arg]` names no option, or is a positional and `T` has no `[]str` field |
| `Invalid(arg)` | `args[arg]` is a value its option cannot take, such as `many` for an `int`, or an option that needs a value comes last |
| `Missing(field)` | The required option of `T`'s field number `field` (counted from 0 in declaration order) was not given; of several, the first is reported |
| `OutOfMemory` | The arena could not hold the positionals |

The payloads are indexes rather than strings because an error's payload holds no reference. Look the argument up in the `args` you passed. `cli.Error` is open, so a `match` on it keeps a `_` arm.

## Memory and cost

With `cli.Args`, the `str` values in the result are views of `args`, so the result borrows both `a` and `args` (`from a, args`). The positionals are a view of `args` too while they are one unbroken run; when options sit between them, they are copied into one list in `a`. `Parse` allocates nothing else, and `Usage` allocates nothing. The generator itself runs at compile time only.

## Examples

### Parse a command line

```mk
// verdict: ok
import std.cli

struct Opts {
    /// Print each file as it is built.
    export verbose: bool
    /// How many jobs to run at once.
    export jobs: ?int
    /// The name of the build.
    export name: str
    /// The files to build.
    export files: []str
}

gen cli.Args(Opts) // writes Opts.Parse and Opts.Usage

export Main(sys: &System): cli.Error|WriteError!void {
    o := try Opts.Parse(sys.arena, sys.args[1..]) // args[0] is the program
    jobs := o.jobs else { 1 }                     // an optional option not given is none
    try sys.Print("build {name} with {jobs} jobs\n", (name: o.name, jobs))
    for f in o.files {
        if o.verbose {
            try sys.Print("  {f}\n", (f))
        }
    }
}
```

```text
$ mk run build.mk -- --verbose --jobs=4 --name release a.mk b.mk
build release with 4 jobs
  a.mk
  b.mk
```

- `sys.args[0]` names the program itself, so the options start at `sys.args[1..]`.
- Without `--name`, `Parse` fails with `Missing`, and `Main` returns that error.

### Print help

```mk
// verdict: ok
import std.cli
import std.proc

struct Opts {
    /// Show this help and exit.
    export help: bool
    /// Write the result here.
    export out: str
    /// Stop after this many lines.
    export limit: ?int
    /// Leave files unchanged.
    export dry_run: bool
    /// The files to read.
    export files: []str
}

gen cli.Args(Opts)

export Main(sys: &System): WriteError!void {
    o := Opts.Parse(sys.arena, sys.args[1..]) else {
        var err := sys.Stderr()
        try err.Str("usage: tidy [options] files...\n")
        try Opts.Usage(mut err)
        try err.Flush()
        proc.Exit(2)
    }
    if o.help { // --help skips the check for the required --out
        var out := sys.Stdout()
        try out.Str("usage: tidy [options] files...\n")
        try Opts.Usage(mut out)
        try out.Flush()
        return
    }
    try sys.Print("{n} files to {out}\n", (n: o.files.Len(), out: o.out))
}
```

```text
$ mk run tidy.mk -- --help
usage: tidy [options] files...
Options:
  --help         Show this help and exit.
  --out <str>    Write the result here. (required)
  --limit <int>  Stop after this many lines.
  --dry-run      Leave files unchanged.
Arguments:
  <files>...     The files to read.
```

- Without `--help` and without `--out`, `Parse` fails, and the program prints the same help to standard error and exits with status 2.
- `Usage` writes to any `Writer`.

### Explain an error

```mk
// verdict: ok
import std.cli

struct Opts {
    /// The name of the build.
    export name: str
    /// How many jobs to run at once.
    export jobs: int
}

gen cli.Args(Opts)

// Explain turns a cli.Error into a message. The payloads are indexes:
// into args for Unknown and Invalid, into Opts's fields for Missing.
Explain(a: &Arena, args: []str, e: cli.Error): OutOfMemory!str from a, args {
    return match e {
        cli.Unknown(arg) { try a.Fmt("unknown argument {s}", (s: args[arg])) }
        cli.Invalid(arg) { try a.Fmt("bad value at {s}", (s: args[arg])) }
        cli.Missing(field) {
            names := ["--name", "--jobs"]
            try a.Fmt("{s} is required", (s: names[field]))
        }
        _ { "out of memory" }
    }
}

Show(sys: &System, args: []str): OutOfMemory|WriteError!void {
    o := Opts.Parse(sys.arena, args) else e {
        msg := try Explain(sys.arena, args, e)
        try sys.Print("error: {msg}\n", (msg))
        return
    }
    try sys.Print("name={name} jobs={jobs}\n", (name: o.name, jobs: o.jobs))
}

export Main(sys: &System): OutOfMemory|WriteError!void {
    a1 := ["--name", "x", "-j", "3"] // no short options
    try Show(sys, a1[..])
    a2 := ["--name", "x", "--jobs", "many"]
    try Show(sys, a2[..])
    a3 := ["--name", "x", "--jobs"] // no value at the end
    try Show(sys, a3[..])
    a4 := ["--jobs", "2"]
    try Show(sys, a4[..])
    a5 := ["--name", "--jobs", "2"] // --name takes "--jobs", so "2" is a positional
    try Show(sys, a5[..])
}
```

```text
$ mk run errors.mk
error: unknown argument -j
error: bad value at many
error: bad value at --jobs
error: --name is required
error: unknown argument 2
```

## API

<!-- api:begin -->
Stability: Stable.

### `Args`

```
export Args(g: mut Gen, t: Type)
```

The generator behind `gen cli.Args(T)`: it writes a command-line parser
and a usage printer for the struct T, from T's fields and their `///`
comments: `T.Parse(a: &Arena, args: []str): cli.Error!T from a, args`
and `T.Usage(w: mut Writer): WriteError!void`.

Each field is one argument. A bool field is a flag (`--name`, or
`--name=true` and `--name=false`); an int or str field is a required
option (`--name V` or `--name=V`); a ?int or ?str field is an optional
one; one []str field takes the positional arguments. The option's name
is the field's with `_` written `-`, so `dry_run` is `--dry-run`. Every
field must be exported; another field, or a field of another type, is
E0903 at that field.

Parse rules: `--` ends the options; `-` alone and any argument not
starting with `-` is a positional; there are no short options, so `-x`
is Unknown. An option that takes a value takes the next argument,
whatever it is. The last of a repeated option wins. Parse stops at the
first error. Unknown and Invalid carry the index into args, Missing the
index of the field among T's fields; of several missing options, the
first declared is reported. When T has a field `help: bool` that ends
true, Parse skips the required checks and gives 0 or "" to each
required option not given, so the program can print Usage; Unknown and
Invalid still fail. The str values are views of args, and so are the
positionals while they are one unbroken run; otherwise they are copied
into one list in a.

Usage writes an `Options:` list and an `Arguments:` list, leaving out an
empty one, with each field's `///` text, and marks a required option
`(required)`.

Fails the generator at the first field that cannot be an argument.
O(fields squared) at compile time (the help column); allocates in the
run's arena.

### `Error`

```
export open type Error = Unknown | Missing | Invalid | OutOfMemory
```

Every way T.Parse fails.

### `Invalid`

```
export error Invalid(arg: int)
```

The argument at this index holds a value its option cannot take, or is
an option with no value at the end of args.

### `Missing`

```
export error Missing(field: int)
```

The required option of the field at this index was not given.

### `Option`

```
export struct Option
```

One field's command-line policy for Options. Use ..zero for the
settings the field does not need. A rule on []str turns a positional
list into a repeatable option. []int is always repeatable.

Fields:

- `field: str`: The field name as written in the struct.
- `short: u8`: An ASCII letter, or zero for no short spelling.
- `min: ?int`: Inclusive lower and upper bounds for each integer.
- `max: ?int`
- `fallback: ?str`: Text to parse if the option and environment entry are both absent.
- `env: ?str`: Name to look up in the bindings supplied to ParseEnv.
- `group: ?str`: At most one field in this group can occur on the command line.
- `choices: ?[]str`: Accepted string values, or the names of the subcommands.
- `command: bool`: Take the first positional word as a command instead of an option.

### `Options`

```
export Options(g: mut Gen, t: Type, rules: []Option)
```

Emits Parse, ParseEnv, Usage and Completions for a struct. Supply an
imported const of type []cli.Option. Bool fields are switches. Int
and str fields are required unless given a fallback. ?int and ?str
are optional. []int and named []str options collect every occurrence.
An unlisted []str collects positional words. The command field, if
present, is str or ?str with choices. An unrecognized first positional
word is left for the positional list when the command is optional.

Parse takes an arena and the arguments without the executable name.
ParseEnv also takes a slice of (name: str, value: str) bindings. The
last binding for a name applies only if the option was omitted. No
ambient environment is read. Scalars and one contiguous positional run
borrow strings. Repeated string options and interrupted positional lists
copy strings into the arena. Failed parses retain arena allocations
until reset. Help skips missing required values as in Args.

Generation compares fields and rules at compile time. Runtime uses
one pass over arguments, plus choice checks and one scan of bindings
per absent environment option: O((arguments + bindings) * options).
Usage and Completions write constants.

### `Reason`

```
export enum Reason
```

Why the arguments or an explicitly supplied binding could not be used.

Variants:

- `UnknownOption`
- `MissingOption`
- `MissingValue`
- `InvalidValue`
- `InvalidEnvironment`
- `Conflict`

### `Unknown`

```
export error Unknown(arg: int)
```

An argument at this index of args names no option, or is a positional
and T takes none.

### `UsageError`

```
export error UsageError(reason: Reason, field: int, option: int, arg: int)
```

Zero-based positions. field is the declaration index, or -1 for an
unknown argument. option and arg index the option and offending value.
Missing options have neither (-1). For InvalidEnvironment, option is
-1 and arg indexes the binding. Conflict names the second option.

<!-- api:end -->
