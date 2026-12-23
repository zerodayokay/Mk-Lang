# Standard library workloads

The 29 packages under `Dogfoods/` exercise the library through public APIs. Pick a subsystem to run a group of applications. The same application can appear in several groups. The runner selects it once.

```sh
go run ./tools/dogfood list -chunk storage,scheduling
go run ./tools/dogfood run -chunk formats -target x86_64-windows -modes llvm-dev,native-dev,llvm-release
go run ./tools/dogfood run -only recovery -target x86_64-linux -modes llvm-dev
```

## Subsystem map

Each directory under `std/` belongs to one group, including its children. The `corpus` and `testdata` directories contain fixtures. The table describes workloads, not measured line coverage or a guarantee about every API.

| Chunk | Library directories | Programs | What to check |
| --- | --- | --- | --- |
| `memory` | `core`, `mem`, `raw`, `coll` | `depot`, `lox`, `orderbook`, `imgproc`, `recovery` | Warehouse reconciliation, stale handles, bounded order queues, cyclic lists and suspended callbacks across forced collection. |
| `numbers` | `big`, `decimal`, `math`, `simd` | `bigcalc`, `imgproc`, `tracer`, `orderbook`, `ledger`, `readings` | Exact bit limits, checked price scales, decimal output and image comparisons across odd widths. |
| `text` | `ascii`, `text`, `encoding`, `regex` | `textkit`, `mgrep`, `ledgercheck`, `readings` | Short reads, broken UTF-8, normalized keys and regular expressions. |
| `formats` | `binary`, `csv`, `json`, `compress` | `ledgercheck`, `orderbook`, `pack`, `notes`, `kvd`, `ledger`, `readings` | WAL and snapshot fields, CSV quote and length errors across refills, skipped JSON keys and compressed streams. |
| `identity` | `crypto`, `hash`, `uuid`, `x509`, `tls` | `pack`, `bigcalc`, `fetch`, `relay`, `edgecache`, `readings` | Reused Ed25519 verification keys, changed signatures and certificate trust at a fixed time. Readings groups canonical and compact UUIDs. The PostgreSQL and SQL Server Kit tests exercise UUID byte order. |
| `network` | `net`, `quic`, `http`, `websocket`, `url` | `edgecache`, `chat`, `fetch`, `relay` | Cache privacy, conditional requests and framed captures. HTTP/2 and HTTP/3 also have direct module tests. |
| `storage` | `fs`, `db` | `notes`, `kvd`, `recovery`, `pack`, `ledger` | Row budgets, extension startup, WAL recovery, torn records and sparse file changes. |
| `scheduling` | `atomic`, `sync`, `task`, `rt`, `runtime`, `sim`, `time` | `recovery`, `raft`, `cron`, `chat`, `wordlab` | Worker joins, crashes between commits, cancellation, eight producers, timeouts and task scheduling. |
| `system` | `proc`, `term`, `cli`, `log` | `procman`, `fm`, `cron`, `mgrep` | Child process and terminal behavior, log errors and command-line validation. |
| `platform` | `sys`, `lc`, `linux`, `libc`, `dl`, `vm`, `free`, `mmio` | `libprobe`, `kernel`, `procman`, `wordlab` | Page lifetimes, shared-memory transfers across alignments, loader failures and freestanding binaries. |
| `graphics` | `gpu`, `window`, `image` | `scene`, `sketch`, `imgproc`, `genesis` | Native shader compilation, shader rejection, compressed copy edges, render comparisons, resizing and clipped painting. |
| `generation` | `build`, `target`, `pkg`, `codegen`, `derive`, `dyn`, `testing` | `lox`, `notes`, `orderbook`, `mgrep`, `scene` | Package builds, derived parsers, generated code and tests that must select a case. |

## What the workloads establish

- `ledger` imports one file per transaction. A second file supplies independent balances. The application uses the config, sql, sqlite and intl Kits. Its rehearsal opens the same simulated disk three times to check rollback, commit and replay.
- `ledgercheck` streams two representations of the same ledger. Its fixture generator computes independent totals and hashes for 8,192 pairs. Smaller cases change read boundaries without changing the expected result. The 4 MiB limit applies to arena storage.
- `edgecache` drives an offline origin and clock. Requests exercise privacy rules, invalidation and a 4,096-request loop. Fixed trust roots and a fixed instant make certificate results reproducible. These cases do not contact a live TLS peer.
- `recovery` opens a ledger after simulated crashes and checks conservation of balances. It distinguishes damaged records from incomplete tails. CRC32C detects accidental damage. It provides no authentication.

## Choosing a gate

Use `list -chunk` for a workload inventory, `-changed` for the import index and `cover` to collect line coverage. Direct library tests handle internal failure paths such as HTTP field insertion with a failing allocator. A selected Mk test fixture must run at least one test.

Memory budgets, size limits, operation counts and fixed input sets make resource regressions repeatable. They do not measure elapsed speed. Keep performance measurements on a dedicated benchmark host.

Check the runner's target and case statuses. A freestanding ELF check without QEMU verifies the binary layout only. Offscreen rendering and headless event tests leave desktop interaction and presentation untested. Use the relevant platform gates before shipping.
