# Mk documentation

Read the searchable documentation website at **[zerodayokay.github.io/Mk-Lang](https://zerodayokay.github.io/Mk-Lang/)**, built directly from the Markdown files here. [The README](../README.md) says what Mk is and how to build it. Start with the tour, then read the memory model. Use the rest as you need it.

## Learn the language

- [Overview](overview.md): a tour of the language, one feature at a time, for programmers who know C, Go or Rust. Start here.
- [Writing Mk without having seen it](agents.md): for agents and programmers whose habits come from Rust, Go or Zig: the semantic habits that fail in Mk, the one spelling for each, and the code each hits.
- [Memory](memory.md): ownership, moves and borrowing. Each rule the compiler checks comes with an accepted program, a rejected one and the fix.
- [Cookbook](cookbook.md): short, complete programs for everyday tasks: files, maps, tasks, errors, HTTP, processes and C. Copy one and change it.
- [Examples](examples.md): complete programs, from a web service to a small kernel.

## Look things up

- [Reference](reference.md): the language and the standard library, section by section, ending with the prelude and every library signature.
- [Standard library](std/README.md): allocators, I/O, errors, naming, stability levels, and what each module is for (including [native GPU programming in `std.gpu`](std/gpu.md)).
- [Errors](errors.md): every error code, what triggers it and how to fix it. `mk explain E0503` prints one.
- [Grammar](grammar.md): the grammar in EBNF-style notation, for tool writers.

## Tools

- [Tools](tools.md): the `mk` command, the diagnostic format, `mk fix`, `mk query` and the JSON they write.
- [Packages](packages.md): manifests, dependencies, versions, `pkg.sum` and workspaces.
- [Editors](editors.md): `mk lsp` in VS Code and other editors.

## Writing larger programs

- [Style](style.md): how Mk code is written, and the rules `mk fmt` and `mk fix --canonical` apply.
- [Codebase](codebase.md): how to lay out a program of many modules, and how a library grows without breaking its users.

## Kits

See the [Kits overview](kits.md) for how first-party kits are organized, installed, and vendored.

- [archive](../kits/archive/README.md) streams tar and ZIP files and limits extraction.
- [config](../kits/config/README.md) combines typed defaults with TOML, environment variables and command-line arguments.
- [ecmaregex](../kits/ecmaregex/README.md): ECMA-262 regular expressions over `std.text.wtf8` (`Wtf8`) and `[]u16` code units.
- [font](../kits/font/README.md) reads TrueType fonts, sets lines of text and draws glyphs into an atlas.
- [geometry](../kits/geometry/README.md) traces rays and places objects in double precision, and packs row-major transforms for shaders.
- [httpkit](../kits/httpkit/README.md) handles multipart forms, content negotiation, conditional requests, cookies and resumable transfers.
- [image](../kits/image/README.md): borrowed GIF and WebP frames, bounded JPEG decoding and PNG delegation through `std.image`.
- [intl](../kits/intl/README.md): pure-Mk ECMA-402 internationalization (locales, collation, plurals, numbers, dates, calendars, relative time, lists, display names, segmentation).
- [mssql](../kits/mssql/README.md): SQL Server TDS 7.4/8.0 client with TDS-encapsulated & strict TLS, `sp_executesql`, `CallProc`, transactions, pooling, and Windows Named Pipes / SSPI.
- [pg](../kits/pg/README.md): pure-Mk, zero-`unsafe` PostgreSQL v3.0 client with SCRAM-SHA-256, `SSLRequest` TLS, LRU statement cache, binary codecs, pipelining, `COPY`, `LISTEN`/`NOTIFY`, and pooling.
- [redis](../kits/redis/README.md): pure-Mk, zero-`unsafe` Redis / Valkey RESP3 & RESP2 client with `HELLO 3`, ACL auth, TLS/Unix, full typed commands, Streams, Lua, pipelining, transactions, `PubSub`, and pooling.
- [sandbox](../kits/sandbox/README.md) reports platform capabilities and previews policies for Linux, Windows and macOS.
- [sql](../kits/sql/README.md) generates row decoders and checks migrations and fixtures.
- [sqlite](../kits/sqlite/README.md): embedded multi-thread WAL SQLite (`SQLITE_THREADSAFE=2`) with Mk's `Io`-routed VFS and `std.sim` crash-recovery parity.
- [sqlitenative](../kits/sqlitenative/README.md) adds SQLite's own file layer to the sqlite kit, for a database that several processes open.
- [telemetry](../kits/telemetry/README.md) records bounded service metrics and exports snapshots with optional trace exemplars.

## Background

- [Kit candidates](design/kit-candidates.md) compares library proposals against application fixtures.
- [Rationale](rationale.md): why Mk has the features it has, and what it takes from Rust, Zig and Go.
- [Compiler](compiler.md): how the compiler is built, for people who work on it.
- [Contributing](../CONTRIBUTING.md): how to build, test and change Mk.
