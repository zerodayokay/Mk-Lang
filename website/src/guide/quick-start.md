---
description: Run a one-file Mk program, build an optimized executable, make a package with mk new, and meet mk check, mk test, mk fmt and mk explain.
---

# Quick start

Start in an empty directory with [Mk installed](./installation). Run `mk version` to confirm your terminal can find the compiler and its LLVM tools. You'll run a single file, fix a compiler error and create a package.

## Hello world

Save this as `hello.mk`.

```mk
// verdict: ok
export Main(sys: &System): WriteError!void {
    try sys.Print("hello, world\n")
}
```

```text
$ mk run hello.mk
hello, world
```

`mk run` compiles the file to a native executable and runs it. To check an edit without building, use `mk check`. To keep an executable, use `mk build`.

```sh
mk check hello.mk
mk build hello.mk
mk build --release hello.mk
```

A successful check prints nothing. The two builds write to the same file in the current directory, `hello` on Linux and macOS or `hello.exe` on Windows.

Development builds check contracts and record the path an error takes through `try`. Release builds optimize the executable and omit those checks and traces. Both profiles check arithmetic and bounds. See [build profiles](/tools/#mk-build) for the other options.

## Arguments and the exit status

Save this version as `greet.mk`. Arguments after `--` go to the program. `sys.args[0]` is the program's own path, so `sys.args[1]` is the first argument you supply. When `Main` returns an `int`, the process uses that number as its exit status.

```mk
// verdict: ok
export Main(sys: &System): int {
    if sys.args.Len() < 2 {
        sys.PrintErr("usage: greet NAME\n") else {} // ignore a failed write
        return 2                                    // the exit status
    }
    name := sys.args[1]
    sys.Print("hello, {name}\n") else {}
    return 0
}
```

```text
$ mk run greet.mk
usage: greet NAME
$ echo $?
2
$ mk run greet.mk -- Ada
hello, Ada
```

The first run prints a usage message and exits with status 2. On Linux and macOS, `echo $?` prints that status. In PowerShell, use `$LASTEXITCODE` immediately after the run.

`Main` may return `void`, `int`, `E!void` or `E!int`. An error that leaves `Main` is printed and the process exits with status 1 ([errors from `Main`](/reference/language/errors#errors-from-main)).

## When the compiler says no

Save this as `count.mk`. The loop tries to change a binding declared without `var`.

```mk
// verdict: reject E0404
export Main(sys: &System): WriteError!void {
    total := 0
    for i in 1..4 {
        total += i // <- E0404
    }
    try sys.Print("{total}\n")
}
```

```text
$ mk run count.mk
count.mk:4:9: E0404 assign-immutable: total is not var and is already assigned
    |         total += i // <- E0404
    |         ^^^^^^^^^^
    declared_at: count.mk:2:5
    fix (proven): declare it var so it may be assigned again or borrowed mut
    explain: mk explain E0404
1 error
```

Follow `declared_at` to line 2. Mk can prove that inserting `var` there repairs the assignment. First inspect the proposed change, then apply it and run the program.

```sh
mk fix --dry-run count.mk
mk fix count.mk
mk run count.mk
```

The program now prints `6`. The range `1..4` includes 1, 2 and 3. For an unfamiliar error, `mk explain E0404` shows the rule and examples. See [reading a diagnostic](/reference/errors#reading-a-diagnostic) for the other fields.

## A package

To split a program across files, create a package. Run these commands from the directory containing your examples.

```sh
mk new greeter
cd greeter
mk run
```

```text
hello from greeter
```

`mk new` creates two files.

```text
greeter/
  pkg.mk          the manifest
  src/
    main.mk       export Main
```

The manifest is a constant that the compiler evaluates.

```mk
// verdict: parse
const Package = pkg.Package(
    name: "greeter",
    mk: "0.16",
    bins: [pkg.Bin(name: "greeter", root: "src", subsystem: "console")],
)
```

Inside a package, `mk run`, `mk build` and `mk test` work on the package when you omit the file name. [Modules and packages](./modules) covers imports, and [packages](/tools/packages) covers dependencies.

## The everyday commands

| Command | What it does |
|---|---|
| `mk run [file]` | Build, then run. Arguments after `--` go to the program |
| `mk build [--release] [file]` | Build the executables |
| `mk check [file]` | Check without building. Prints nothing when the code is correct |
| `mk test` | Build every `test` block and run each in its own process |
| `mk fmt --check` | List unformatted files. Run `mk fmt` to format them in place |
| `mk fix` | Apply the fixes the compiler can prove, such as a missing `var` |
| `mk explain E0404` | Explain an error code, with a rejected and an accepted example |
| `mk doc` | Print a package's public API as Markdown or HTML |
| `mk query members List` | Ask the checked program a question, here the methods of `List` |
| `mk lsp` | The language server, for [editors](/tools/editors) |

[The mk command](/tools/) documents every command and flag.

## Next

- [Build a word counter](./first-program) with input, error handling, sorting and a test.
- [Use the compiler from an agent](./agent-workflow) to inspect a repair and enforce a policy.
- [Replay an ordering bug](./replay) in a program with two concurrent tasks.
