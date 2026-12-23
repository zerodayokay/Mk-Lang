---
description: The Mk reference - the language rule by rule, the memory model, every error code, the grammar, the standard library, and first-party kits.
---

# Reference

The reference states every rule of the language and the library. To learn Mk in order, read the [guide](/guide/) first and come here to look something up.

## The language

[The language reference](./language/) covers each construct with an example, its output, the rules, and the errors the compiler reports.

| Section | What it covers |
|---|---|
| [Start here](./language/) | The program, printing, and how to read the examples |
| [2. Lexical rules](./language/lexical-rules) | Source text, comments, names, keywords, literals, operators |
| [3. Types and kinds](./language/types-and-kinds) | Numbers, `str`, slices, arrays, optionals, results, records, conversions; which values copy and which move |
| [4. Declarations](./language/declarations) | Structs, enums, constants, globals, functions and methods, layout |
| [5. Statements](./language/statements) | Bindings, assignment, `if`, `for`, `match`, `defer`, `return`, tail calls |
| [6. Patterns](./language/patterns) | What `match`, `if x := e` and destructuring can bind |
| [7. Expressions](./language/expressions) | Operators and precedence, indexing, literals, calls, function values |
| [8. Ownership and borrowing](./language/ownership-and-borrowing) | Moves, borrows, `from` and `into`, linear values |
| [9. Errors](./language/errors) | Error sets, `E!T`, `fail`, `try`, `else`, `onerr`, panics |
| [10. Generics and interfaces](./language/generics-and-interfaces) | Type parameters, bounds, `interface`, `impl`, specialization, `const` parameters |
| [11. Compile time](./language/compile-time) | `const` evaluation, `fields`, writing generators |
| [12. Concurrency](./language/concurrency) | `Io`, `scope`, tasks, channels, cancellation |
| [13. Modules and build](./language/modules-and-build) | Modules, `import`, `export`, targets |
| [14. Unsafe and C](./language/unsafe-and-c) | `unsafe`, raw pointers, `extern`, C imports, `asm` |
| [15. Contracts and tests](./language/contracts-and-tests) | `requires`, `ensures`, `invariant`, `test` blocks |
| [16. Habits from other languages](./language/habits-from-other-languages) | C, Go, Rust and Zig forms, and what to write instead |
| [17. Module map](./language/module-map) | The standard library's modules |
| [18. Library surface](./language/library-surface) | Every exported signature of the standard library |
| [19. Test prelude](./language/test-prelude) | Names the reference's examples use without declaring them |

## Rules and diagnostics

| Page | Use it to |
|---|---|
| [Memory model](./memory) | Look up an ownership or borrowing rule. Each comes with an accepted program, a rejected one and the fix |
| [Error codes](./errors) | Find what an error code means and how to fix it. `mk explain E0503` prints the same |
| [Grammar](./grammar) | Read the grammar in EBNF-style notation, for tool writers |
| [Writing Mk without having seen it](/guide/agents) | Semantic habits from Rust, Go and Zig mapped to Mk spellings and error codes |

## The standard library and kits

[The library guide](./std/) explains the conventions every module shares: allocators and arenas, `Io`, errors, cancellation and stability levels. Each of the 47 modules has its own page, from [`std.core`](./std/core), the prelude every program sees, to [`std.http`](./std/http), [`std.quic`](./std/quic), [`std.json`](./std/json), [`std.gpu`](./std/gpu) and [`std.window`](./std/window).

[First-party kits](./kits/) ship alongside `mk`. Run `mk kits` to list installed libraries and `mk install --kit <name>` to add one to a project offline.

| Kit | Covers |
|---|---|
| [`archive`](./kits/archive) | Streaming tar and ZIP creation, listing and extraction with explicit size limits |
| [`config`](./kits/config) | Typed settings from defaults, TOML, environment variables and command-line arguments |
| [`ecmaregex`](./kits/ecmaregex) | ECMA-262 RegExp engine (`d`/`g`/`i`/`m`/`s`/`u`/`v`/`y` flags, lookbehind, step budgets) over `Wtf8` and `[]u16` |
| [`font`](./kits/font) | TrueType fonts, kerning, lines with mixed directions, clear small text and a glyph atlas |
| [`geometry`](./kits/geometry) | Rays, cameras, transforms and GPU packing |
| [`httpkit`](./kits/httpkit) | Encoding preferences, validators, cookies, ranges and streaming multipart forms |
| [`image`](./kits/image) | Borrowed GIF and WebP frames, bounded JPEG decoding and PNG delegation |
| [`intl`](./kits/intl) | Pure-Mk CLDR 47 + UCA 16.0.0 internationalization across 12 submodules and all 18 ECMA-402 calendars |
| [`mssql`](./kits/mssql) | SQL Server TDS 7.4/8.0 client with TDS-encapsulated & strict TLS, `sp_executesql`, `CallProc`, transactions, pooling, and Windows Named Pipes / SSPI |
| [`pg`](./kits/pg) | Pure-Mk, zero-`unsafe` PostgreSQL v3.0 client with SCRAM-SHA-256, `SSLRequest` TLS, LRU statement cache, binary codecs, pipelining, `COPY`, `LISTEN`/`NOTIFY`, and pooling |
| [`redis`](./kits/redis) | Pure-Mk, zero-`unsafe` Redis / Valkey RESP3 & RESP2 client with `HELLO 3`, ACL auth, TLS/Unix, full typed commands, Streams, Lua, pipelining, transactions, `PubSub`, and pooling |
| [`sandbox`](./kits/sandbox) | Platform capabilities and policy previews for Linux, Windows and macOS |
| [`sql`](./kits/sql) | Generated row decoders, migration history checks and database fixtures |
| [`sqlite`](./kits/sqlite) | Embedded multi-thread WAL SQLite 3.54.1 with FTS5 and 100% `Io`-routed VFS (`std.sim` ACID recovery) |
| [`sqlitenative`](./kits/sqlitenative) | SQLite's own file layer for the `sqlite` kit: locks between processes and the system's flushes |
| [`telemetry`](./kits/telemetry) | Bounded metrics, trace exemplars and Prometheus and JSON snapshots |

## Finding a name

- `mk query members List` lists a type's methods with their signatures.
- `mk query find` searches the library by a word you know from another language.
- `mk doc --std std.fs` prints one module's API.
- The site search (<kbd>/</kbd> or <kbd>Ctrl</kbd> <kbd>K</kbd>) covers every page here.

[The mk command](/tools/) documents these and every other command.

::: tip Generated from the repository
The reference pages are built from the Markdown in the repository's [`doc/`](https://github.com/zerodayokay/Mk-Lang/tree/main/doc) directory, whose examples the compiler's test suite checks. "Edit this page" on each of them opens its source file.
:::
