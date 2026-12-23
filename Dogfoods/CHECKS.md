# Following a library operation

Start with one public operation. The links below identify examples, checks and workloads you can run from this checkout. A link says where to look. Only a run report can tell you what passed, skipped or executed. A dash means there is no link here for that category.

After a [coverage run](README.md#library-coverage), use the first column to find matching entries in `coverage.evidence.operations`. For example, from the directory containing the JSON report, run

```sh
jq '.coverage.evidence.operations[] | select(.lookup == "std.core.Slice:TopK")' dogfood-cover.json
jq '.coverage.evidence.targets' dogfood-cover.json
```

The `lookup` label keeps the declared receiver of an alias. For a Kit it omits the build's package suffix. Several entries can match. Use the complete `id` to distinguish them. Check `applications`, `test_sites_in` and `generated_sites_in` separately. The `executed_by` list identifies individual passing cases with positive counters, including the target. Use `dogfoods[].runs[].cases` to check the results for those cases.

An application might reach the operation through another function. For instance, the public `std.text.Source` is an alias of a core port. Conversely, Relay directly names `Registry.Capture` in its optional metrics handler. A passing load run with that handler disabled cannot verify a scrape. Use the linked integration test for the endpoint.

## Selected operations

| Lookup | Example or contract | Test | Fuzz target | Benchmark or resource check | Consumer |
|---|---|---|---|---|---|
| `std.core.Slice:TopK` | [Prefix order](../doc/std/core.md) | [Ties and permutations](../std/core/tests_select.mk) | — | [Five patterns](../tests/bench/idiomatic/topk/bench.json) | [orderbook](orderbook/src/book/trades.mk) |
| `std.core.Map:Entry` | [Lazy insertion](../doc/std/core.md) | [Hash counts](../std/coll_entry_hashcount_test.go) | — | [Hit rates](../tests/bench/idiomatic/mapentry/bench.json) | — |
| `std.coll.IndexMap:Entry` | [First occurrence](../doc/std/coll.md) | [Ordered histories](../std/coll/tests_indexmap_entry.mk) | [fuzz_indexmap_history](../tests/stdlib/indexmap.mk) | [Eight lines](../tools/stdprofile/workload/maps.mk) | [textkit](textkit/src/order/uniq.mk) |
| `std.coll.FixedRing:Overwrite` | [Eviction](../doc/std/coll.md) | [Wraparound](../std/coll/tests_fixedring.mk) | — | — | [chat](chat/src/hub/history.mk) |
| `std.coll.PriorityQueue:Sweep` | [Cancellation](../doc/std/coll.md) | [Removal](../std/coll/tests_pqueue_sweep.mk) | — | — | [orderbook](orderbook/src/book/engine.mk) |
| `std.coll.BTree:RangeInclusive` | [Highest tick](../doc/std/coll.md) | [Endpoint model](../std/coll/tests_btree_range.mk) | — | — | [orderbook](orderbook/src/book/trades.mk) |
| `std.coll.HeapBTree:Ensure` | [Heap ownership](../doc/std/coll.md) | [Refusal and retry](../std/coll/tests_btree_ensure.mk) | — | — | [orderbook](orderbook/src/book/ladder.mk) |
| `std.binary.Cursor:U32` | [Checked reads](../doc/std/binary.md) | [Go wire values](../std/std-binary_test.go) | — | — | [kvd](kvd/src/snap/snap.mk) |
| `std.binary.Writer:Bytes` | [Writing bytes](../doc/std/binary.md) | [Written bytes](../std/binary/tests_binary.mk) | — | — | [kvd](kvd/src/snap/snap.mk) |
| `std.text.Source:Reader` | [Short reads](../tools/stdprofile/workload/records.mk) | [Source state](../std/text/tests_reader.mk) | — | [Read caps](../tests/bench/idiomatic/csvread/bench.json) | [ledgercheck](ledgercheck/src/main/generate.mk) |
| `std.csv.Records:Next` | [Borrowed fields](../doc/std/csv.md) | [CSV rows](../std/csv/tests_csv.mk) | [FuzzSTDCSV_Records](../std/std-csv_fuzz_test.go) | [Read caps](../tests/bench/idiomatic/csvread/bench.json) | [ledger](ledger/src/main/input.mk) |
| `std.mem.Counting:Totals` | [Snapshots](../doc/std/mem.md) | [Counter deltas](../std/mem/tests_wrappers.mk) | — | [Per operation](../tools/stdprofile/workload/main.mk) | — |
| `kit.archive.Decoder:Next` | [ZIP stream](../kits/archive/README.md) | [Entry reads](../kits/archive/tests_read.mk) | [fuzz_archive_stream](../kits/archive/tests_fuzz.mk) | [Memory](../kits/archive/tests_memory.mk) | [pack](pack/src/main/portable.mk) |
| `kit.config.Bind:Text` | [Layer precedence](../kits/config/README.md) | [Missing value](../kits/config/tests_read.mk) | — | — | [cron](cron/src/main/preferences.mk) |
| `kit.geometry.Ray:Triangle` | [Open bounds](../kits/geometry/README.md) | [Intersection](../kits/geometry/tests_rays.mk) | [fuzz_geometry](../kits/geometry/tests_fuzz.mk) | [Mesh](../tests/bench/app/tracer/bench.json) | [tracer](tracer/src/geom/shapes.mk) |
| `kit.geometry.Affine:Inverse` | [Singular limit](../kits/geometry/README.md) | [Exact rationals](../std/kit_geometry_exact_test.go) | [fuzz_placement](../kits/geometry/tests_fuzz_placement.mk) | — | — |
| `kit.httpkit.form.Decoder:Next` | [Multipart](../kits/httpkit/README.md) | [Field bodies](../kits/httpkit/form/tests_stream.mk) | [fuzz_form_stream](../kits/httpkit/form/tests_fuzz.mk) | [Scratch space](../kits/httpkit/form/tests_fuzz.mk) | [fetch](fetch/src/origin/form.mk) |
| `kit.httpkit.SelectRange` | [Byte ranges](../kits/httpkit/README.md) | [Endpoints](../kits/httpkit/tests_range.mk) | — | — | [fetch](fetch/src/origin/serve.mk) |
| `kit.intl.number.NumberFormat:FormatDecimal` | [Exact amounts](ledger/src/main/report.mk) | [Rounding](../kits/intl/number/tests_precision.mk) | — | — | [ledger](ledger/src/main/report.mk) |
| `kit.sandbox.Platform:Supports` | [Capabilities](../kits/sandbox/README.md) | [Host services](../kits/sandbox/tests_native.mk) | — | — | [procman](procman/src/main/backends.mk) |
| `kit.sql.History:Accept` | [Migrations](../kits/sql/README.md) | [Stamp order](../kits/sql/tests_history.mk) | — | — | [ledger](ledger/src/main/storage.mk) |
| `kit.sqlite.Open` | [Local database](../kits/sqlite/README.md) | [Connections](../kits/sqlite/tests_sqlite_kit.mk) | — | — | [ledger](ledger/src/main/main.mk) |
| `kit.telemetry.Registry:Capture` | [Samples](../kits/telemetry/README.md) | [Live handler](relay/src/main/tests_metrics.mk) | [fuzz_telemetry_readings](../kits/telemetry/tests_history.mk) | [Storage](../kits/telemetry/tests_budget.mk) | [relay](relay/src/main/metrics.mk) |

## Maintaining the links

Add a row when a public operation acquires a useful example or an independent check. Use a small entry point that shows the operation directly. Prefer a named fuzz registration over the corpus directory. The [ordered-map client](../tests/stdlib/README.md) shows how to replay saved inputs and how to run the target under the machine lock. Check the [benchmark contract](../tests/bench/README.md) before comparing times. The [resource workloads](../tools/stdprofile/README.md) check counts and limits without timing.

Run `go test -p 2 -run '^TestOperationGuide$' ./tools/dogfood` from the repository root to check the links, standard-library names and fuzz registrations. This test checks the index. Keep the underlying test, fuzz and workload results alongside the coverage report.
