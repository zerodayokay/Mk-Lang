[![Mk · Systems code agents can verify](website/src/public/banner.png)](https://zerodayokay.github.io/Mk-Lang/)

<p align="center">
  <a href="https://zerodayokay.github.io/Mk-Lang/"><b>Documentation</b></a>　·　
  <a href="https://zerodayokay.github.io/Mk-Lang/guide/installation">Install</a>　·　
  <a href="https://zerodayokay.github.io/Mk-Lang/guide/quick-start">Quick start</a>　·　
  <a href="https://zerodayokay.github.io/Mk-Lang/reference/">Reference</a>　·　
  <a href="https://zerodayokay.github.io/Mk-Lang/reference/std/">Standard library</a>　·　
  <a href="https://zerodayokay.github.io/Mk-Lang/reference/kits/">Kits</a>　·　
  <a href="https://zerodayokay.github.io/Mk-Lang/guide/agent-workflow">Agent workflow</a>
</p>

**Mk is a native systems programming language built for both humans and coding agents.** It compiles straight to machine code with no garbage collector, checks ownership and borrowing directly from function signatures, and keeps memory, errors, and side effects explicit.

## A taste of Mk

```mk
import std.json

struct User {
    export name: str
    export role: ?str
    export visits: u32
}

gen json.Codec(User)

Welcome(a: &Arena, raw: str): json.Error!str from a {
    user := try User.ParseJson(a, raw)
    role := user.role else { "guest" }
    return try a.Fmt(
        "hello {name} ({role}), visit #{n}",
        (name: user.name, role, n: user.visits + 1),
    )
}

export Main(sys: &System): json.Error|WriteError!void {
    msg := try Welcome(sys.arena, "{\"name\":\"Ada\",\"role\":\"admin\",\"visits\":41}")
    try sys.Print("{msg}\n", (msg))
}
```

Save as `welcome.mk` and run `mk run welcome.mk`:

```text
hello Ada (admin), visit #42
```

In twenty lines, you can read the entire contract: `gen json.Codec(User)` generates a streaming, zero-tree JSON parser and formatter at compile time; `from a` states that the returned `str` borrows `a` (not `raw`); `json.Error|WriteError!void` declares every failure mode; and nothing allocates or performs I/O without taking an arena or `&System`.

## Why Mk

- **Borrowing you can read in the signature** — No lifetime parameters like `'a`. Functions state `from a` when a return value borrows an input and `into dst` when a reference is stored. `Linear` types cannot be silently dropped, and `defer` handles cleanup in scope order. ([Memory model](https://zerodayokay.github.io/Mk-Lang/guide/memory))
- **Explicit memory and effects** — No hidden global allocator and no ambient I/O. Functions take `&Arena`, `&Alloc`, or `Io` when they need them, and `noalloc` / `nosuspend` guarantees are enforced by the compiler.
- **Honest control flow** — Typed error unions (`Error!T`), explicit `try`, local `else` recovery (`val := map.Get(k) else return none`), checked `Zero()` / `..zero` initialization, and linear-safe `..` destructuring. No exceptions, no implicit conversions, no hidden destructors.
- **Compile-time evaluation and metaprogramming** — Call ordinary Mk functions in `const` initializers (lookup tables, target branching, static slices), walk struct fields statically with `for name, value in fields(&x)`, or emit type-checked code with `gen` and `quote` (`derive.Eq`, `json.Codec`, `cli.Args`, `regex.Matcher`) instead of opaque macros. Run `mk expand` or `mk explain-gen` to inspect every generated line. ([Compile-time code](https://zerodayokay.github.io/Mk-Lang/guide/compile-time))
- **Batteries included** — The standard library covers networking, HTTP/1.1–2, QUIC, TLS, WebSockets, JSON, crypto, compression, GPU/windowing, and freestanding x86-64. First-party offline [Kits](https://zerodayokay.github.io/Mk-Lang/reference/kits/) add PostgreSQL, SQL Server, Redis, SQLite, Regex, Image, Intl, and Sandboxing.
- **Built to be queried and verified** — One `mk` binary compiles (LLVM 21 or native x86-64 dev backend), formats, auto-fixes, runs an LSP server, answers structured compiler queries (`mk query --json`), and [deterministically explores and replays concurrent task schedules](https://zerodayokay.github.io/Mk-Lang/guide/replay).

## Compile-time metaprogramming

No macro language, no runtime reflection. Ordinary functions run in `const` initializers, `fields(&x)` unrolls over any struct's fields at compile time, and `gen` emits plain Mk you can inspect with `mk expand`:

```mk
const Crc32 = BuildCrc32Table() // ordinary Mk function, evaluated at compile time

Dump[T: Fields[Format] + Plain](w: mut Writer, x: T): WriteError!void {
    for name, value in fields(&x) { // unrolled at compile time, typed per field
        try Print(w, "{name}={value}\n", (name, value))
    }
}
```

## Install

<a id="install"></a>
<a id="building-from-source"></a>
<a id="platforms"></a>

Signed release bundles include `mk`, LLVM 21, kits, and offline docs.

**Linux and macOS (Apple silicon):**

```sh
curl -fsSL https://github.com/zerodayokay/Mk-Lang/releases/latest/download/install.sh | sh
```

**Windows (PowerShell):**

```powershell
irm https://github.com/zerodayokay/Mk-Lang/releases/latest/download/install.ps1 | iex
```

Supports Windows (x86-64), Linux (x86-64, AArch64), macOS (Apple silicon; Intel Macs [build from source](https://zerodayokay.github.io/Mk-Lang/guide/installation#building-from-source)), and freestanding x86-64. See [Installation](https://zerodayokay.github.io/Mk-Lang/guide/installation) for manual builds (`Go 1.27+`, `LLVM 21+`) and platform notes.

## One toolchain

<a id="editor-support"></a>

| Command | What it does |
| --- | --- |
| `mk run file.mk` | Compile and run a file or package |
| `mk build --release` | Build an optimized native binary (with ThinLTO and optional PGO) |
| `mk test` | Run unit tests, property tests, fuzzing, or deterministic schedule exploration |
| `mk fmt` / `mk fix` | Format code canonically and apply compiler-proven fixes |
| `mk expand` / `mk explain-gen` | Print generated code or trace where any generated method came from |
| `mk query` | Ask the compiler about types, effects, borrows, or generated code (`--json` for agents) |
| `mk lsp` | Built-in language server for [VS Code, Neovim, Helix, Emacs, and more](https://zerodayokay.github.io/Mk-Lang/tools/editors) |

## Documentation

- [Quick start](https://zerodayokay.github.io/Mk-Lang/guide/quick-start) and [Language guide](https://zerodayokay.github.io/Mk-Lang/guide/)
- [Language reference](https://zerodayokay.github.io/Mk-Lang/reference/) and [Standard library](https://zerodayokay.github.io/Mk-Lang/reference/std/)
- [First-party Kits](https://zerodayokay.github.io/Mk-Lang/reference/kits/) (PostgreSQL, SQL Server, Redis, SQLite, Regex, Image, Intl, Sandbox)
- [Complete programs](https://zerodayokay.github.io/Mk-Lang/examples/programs) and [24 dogfood applications](Dogfoods/README.md)
- [Agent workflow](https://zerodayokay.github.io/Mk-Lang/guide/agent-workflow) and [`llms.txt`](https://zerodayokay.github.io/Mk-Lang/llms.txt) (Markdown editions for coding agents)

## Contributing

[Build and test the compiler](CONTRIBUTING.md) · [Changelog](CHANGELOG.md) · [Report a security issue](SECURITY.md) · [MIT license](LICENSE)
