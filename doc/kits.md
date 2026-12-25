# First-party kits

Kits are first-party libraries maintained in the Mk repository. They ship with the toolchain in `kits/` beside `bin/`. Use them for streaming tar and ZIP archives, typed configuration, ECMA-262 regular expressions, 3D geometry, HTTP application utilities, image decoding, Unicode internationalization, typed SQL projections, PostgreSQL, SQL Server, Redis, OS sandboxing, embedded SQLite and service telemetry.


Keeping these libraries as kits rather than adding them to [the standard library](std/README.md) keeps `std` lean and stable while giving projects offline-ready, version-matched packages:

- **Zero network fetch**: kits are read directly from disk beside the toolchain.
- **Zero `pkg.sum` hashes**: kits are tied to the toolchain, so they add no checksum lines to `pkg.sum`.
- **Zero `unsafe_deps` grants**: first-party kits do not require an `unsafe_deps` entry in your `pkg.mk`, even when a kit wraps platform syscalls (`sandbox`, `mssql`'s Windows SSPI/Named Pipe transport) or a bundled C library (`sqlite`).

## Listing and installing kits

List every kit bundled with the active toolchain:

```sh
mk kits
mk kits --json
```

`mk kits` prints each kit's name, kind, and opening summary from its `README.md`:

```text
archive       kit             Streaming tar and ZIP creation, listing and extraction with explicit resource limits.
config        kit             Typed settings from explicit defaults, TOML files, environment variables and command line arguments.
ecmaregex     kit             Pure-Mk ECMA-262 backtracking bytecode regular expression engine over std.text.wtf8 (Wtf8) and []u16 code units.
font          kit             Text for programs that draw their own surface: TrueType fonts, lines of text, and glyphs as coverage in an atlas.
geometry      kit             Double-precision rays, cameras, intersections and transforms with single-precision matrices and GPU packing.
httpkit       kit             HTTP content negotiation, conditional requests, cookies, resumable transfers and streaming multipart forms.
image         kit             Memory-safe, zero-unsafe, bounded image decoders for Mk built on std.image.
intl          kit             Pure-Mk, zero-C, zero-unsafe internationalization kit (ICU4X zero-copy architecture) backed by deterministic offline-compiled Unicode CLDR 47.0.0 + UCA 16.0.0 binary data (MKCLDR01).
mssql         kit             Native Microsoft SQL Server TDS 7.4 / 8.0 client kit for Mk (x86_64-windows, x86_64-linux, aarch64-linux, aarch64-macos).
pg            kit             Pure-Mk, zero-C, zero-unsafe PostgreSQL v3.0 client kit.
redis         kit             Pure-Mk, zero-unsafe Redis client kit supporting both RESP3 and RESP2 over TCP, Unix domain sockets, and TLS 1.2 / 1.3 (std.tls).
sandbox       kit             Cross-target OS sandboxing kit for Mk (x86_64-windows, x86_64-linux, aarch64-linux, x86_64-macos, aarch64-macos).
sql           kit             Typed row decoding, ordered migration verification and database fixtures.
sqlite        kit             Embedded multi-thread WAL SQLite kit for Mk (SQLITE_THREADSAFE=2, runtime.Blocking disk execution, and 100% Io-routed VFS with deterministic std.sim ACID crash recovery).
sqlitenative  kit             SQLite's own Windows and Linux file layer for the sqlite kit.
telemetry     kit             Bounded service metrics, fixed-bucket histograms, sampled trace references and Prometheus and JSON snapshots.
```

Add a kit to the current package with `mk install --kit`:

```sh
mk install --kit image
```

This adds `pkg.Dep(name: "image", kit: "image")` to `pkg.mk` and formats the manifest in place. Use `--test` to add a kit to `test_deps` only, or `--name <alias>` to import it under a different local name.

> Plain `mk install <name>` checks `seed/first-party.txt` beside `bin/` first and falls back to `kits/`; pass `--kit` to select the bundled `kits/` directory directly.

### Declaring and importing kits

You can also declare kit dependencies directly in `pkg.mk`:

```mk
// verdict: parse
const Package = pkg.Package(
    name: "app",
    mk: "0.16",
    bins: [pkg.Bin(name: "app", root: "src", subsystem: "console")],
    deps: [
        pkg.Dep(name: "image", kit: "image"),
        pkg.Dep(name: "intl", kit: "intl"),
        pkg.Dep(name: "sqlite", kit: "sqlite"),
    ],
)
```

Import the kit root or any of its submodules using the local `name` from `pkg.mk`:

```mk
// verdict: parse
import image
import intl
import intl.locale
import intl.number
import sqlite
```

## Configuration, overrides, and offline vendoring

### Toolchain lookup and `MK_KITS`

Release bundles ship `kits/` next to `bin/`, so `mk` finds bundled kits automatically. When using a `mk` binary built from a source checkout, point `MK_KITS` at the repository's `kits` directory:

```sh
# Linux / macOS
export MK_KITS=/path/to/Mk-Lang/kits

# Windows (PowerShell)
$env:MK_KITS = "C:\path\to\Mk-Lang\kits"
```

To override the kits directory for a single command without changing the environment, pass `--collection kits=<dir>`:

```sh
mk check --collection kits=/path/to/Mk-Lang/kits .
```

Resolution order is `--collection kits=<dir>` > `MK_KITS` > `<toolchain>/kits`.

### Replacing a kit with a local checkout

To test local changes to a kit against your application without modifying your toolchain, add a `replace` entry keyed as `kit:<name>` in the root `pkg.mk`:

```mk
// verdict: parse
const Package = pkg.Package(
    name: "app",
    bins: [pkg.Bin(name: "app", root: "src", subsystem: "console")],
    deps: [pkg.Dep(name: "image", kit: "image")],
    replace: [
        pkg.Dep(name: "kit:image", path: "../my-image"),
    ],
)
```

### Portable offline builds with `mk vendor`

Running `mk vendor` copies every dependency—including kits—into `vendor/<canonical-id>/` and records each kit under its canonical key (`kit:<name>`) in `vendor/index.txt`:

```sh
mk vendor
mk build --offline --locked
```

Because `vendor/index.txt` keys kits by `kit:<name>` rather than a machine-specific path, a vendored project builds offline on CI runners or machines that have neither network access nor a `kits/` directory. See [Packages: Kits and named collections](packages.md#kits-and-named-collections) and [`vendor/`](packages.md#9-vendor) for full manifest and hashing details.

### Running a kit's own test suite

Each kit is a standalone Mk package with its own `pkg.mk` and `test` blocks. From a repository checkout, run its tests directly:

```sh
cd kits/intl
mk test
```

For `kits/sandbox` kernel enforcement tests on Linux, run with `MK_IO=epoll MK_CARRIERS=1 mk test` (see the [sandbox kit](../kits/sandbox/README.md) platform notes).

## Processing database results in bounded space

For small requests, the query and pipeline helpers can keep the entire result in an arena. For a large report, keep the connection and the query metadata alive, then reset a separate arena after using each row, batch or reply. Copy a SQL row into longer-lived storage with `row.Copy(keep)` if later work still needs it.

| Driver | Read incrementally | Stop early and check for reuse |
|---|---|---|
| [PostgreSQL](../kits/pg/README.md) | `Conn.Stream` or `Tx.Stream`, then `Next` or `NextBatch`. A row too large for an empty batch can be retried with a larger byte allowance. | `Close(io)` reads through the server's ready message. Use `Abandon()` if closing fails or to skip the drain. |
| [SQL Server](../kits/mssql/README.md) | `Stream` or `StreamProc`, then `Next` for rows, result boundaries, notices and procedure outputs. Limit each wire token. | `Finish(io)` discards remaining events and reports late errors. Always call `Close()`, which releases the loan without reading. |
| [Redis](../kits/redis/README.md) | `Pipeline.Flush`, then `Next` under a cumulative reply budget. Inspect each result to catch command errors. | `Close(io)` skips unread command results under the same limit. Use `Discard()` on failure or to skip the drain. |

Each reader has exclusive use of its connection. A pool drops a connection left partway through a response. Draining takes time proportional to the unread data. A wire-byte allowance is separate from the storage needed for decoded values, column descriptors, receive buffers and allocator overhead.

To map a result to an application struct, the [sql Kit](../kits/sql/README.md) can
generate a decoder that checks the column names, order, type and nullability.
Use the matching driver generator in a module that imports that driver.
The query, transaction, cancellation and cursor remain under the driver's control.

## Available kits

See [Kit candidates](design/kit-candidates.md) for the application trials behind the allocation tests and the decisions on additional formats.

| Kit | Purpose | Implementation | Supported targets | Install |
|---|---|---|---|---|
| [`archive`](../kits/archive/README.md) | Streaming tar and ZIP files, portable names and bounded extraction | Pure Mk | Hosted targets | `mk install --kit archive` |
| [`config`](../kits/config/README.md) | Typed configuration, explicit source precedence, validation and bounded TOML input | Pure Mk | Hosted targets | `mk install --kit config` |
| [`ecmaregex`](../kits/ecmaregex/README.md) | Full ECMA-262 RegExp engine (`d`/`g`/`i`/`m`/`s`/`u`/`v`/`y` flags, lookbehind, step budgets) over `Wtf8` and `[]u16` | Pure Mk, zero `unsafe` | All targets | `mk install --kit ecmaregex` |
| [`font`](../kits/font/README.md) | TrueType fonts, kerning, lines with mixed directions, clear small text and a glyph atlas | Pure Mk; one `unsafe` module for the system's font on Windows | Hosted targets | `mk install --kit font` |
| [`geometry`](../kits/geometry/README.md) | Rays, cameras, transforms and GPU packing | Pure Mk | Hosted targets | `mk install --kit geometry` |
| [`httpkit`](../kits/httpkit/README.md) | Encoding preferences, validators, cookies, ranges and streaming multipart forms | Pure Mk | Hosted targets | `mk install --kit httpkit` |
| [`image`](../kits/image/README.md) | Borrowed GIF and WebP frames, bounded JPEG decoding and PNG delegation | Pure Mk, zero `unsafe` | All targets | `mk install --kit image` |
| [`intl`](../kits/intl/README.md) | Zero-copy CLDR 47 + UCA 16.0.0 internationalization across 12 submodules and all 18 ECMA-402 calendars | Pure Mk, zero C, zero `unsafe` | All targets | `mk install --kit intl` |
| [`mssql`](../kits/mssql/README.md) | SQL Server TDS 7.4/8.0 client: TDS-encapsulated & strict TLS, `sp_executesql`, `CallProc`, `Tx`/savepoints, `Pool`, Windows Named Pipes & SSPI | Pure Mk wire engine; Windows-only `src/plat/windows` `unsafe_modules` | `x86_64-windows`, `x86_64-linux`, `aarch64-linux`, `aarch64-macos` | `mk install --kit mssql` |
| [`pg`](../kits/pg/README.md) | PostgreSQL v3.0 client: SCRAM-SHA-256, `SSLRequest` TLS, LRU prepared cache, binary codecs, pipelining, `Tx`, `COPY`, `LISTEN`/`NOTIFY`, `Pool` | Pure Mk, zero C, zero `unsafe` | All targets | `mk install --kit pg` |
| [`redis`](../kits/redis/README.md) | Redis / Valkey RESP3 & RESP2 client: `HELLO 3`, ACL `AUTH`, TLS/Unix, full typed commands, Streams, Lua, pipelining, `WATCH`/`MULTI`, `PubSub`, `Pool` | Pure Mk, zero C, zero `unsafe` | All targets | `mk install --kit redis` |
| [`sandbox`](../kits/sandbox/README.md) | Backend availability and policy previews for Linux seccomp and Landlock, Windows jobs, tokens, mitigations and AppContainers with supervised runs of untrusted programs, macOS Seatbelt | Target `unsafe_modules` (`src/plat/*`, `src/confine/windows`) behind safe builders | `x86_64-windows`, `x86_64-linux`, `aarch64-linux`, `x86_64-macos`, `aarch64-macos` | `mk install --kit sandbox` |
| [`sql`](../kits/sql/README.md) | Generated projections, migration history and checked fixtures | Pure Mk, optional driver adapters | Hosted targets | `mk install --kit sql` |
| [`sqlite`](../kits/sqlite/README.md) | Embedded multi-thread WAL SQLite 3.54.1 with FTS5 and 100% `Io`-routed VFS (`std.sim` ACID recovery) | Bundled SQLite 3.54.1 C amalgamation, zero `unsafe` in kit Mk | `x86_64-windows`, `x86_64-linux`, `aarch64-linux`, `aarch64-macos` | `mk install --kit sqlite` |
| [`sqlitenative`](../kits/sqlitenative/README.md) | SQLite's own file layer for the `sqlite` kit: locks between processes and the system's flushes | The `sqlite` kit and its C source, `kernel32.dll` or glibc 2.34 | `x86_64-windows`, `x86_64-linux`, `aarch64-linux` | `mk install --kit sqlitenative` |
| [`telemetry`](../kits/telemetry/README.md) | Bounded metrics, trace exemplars and Prometheus and JSON snapshots | Pure Mk | Hosted targets | `mk install --kit telemetry` |
