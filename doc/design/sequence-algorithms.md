# Sequence algorithms on replay and text workloads

Keep price counting, bar aggregation and account ranking in the [orderbook report](../../Dogfoods/orderbook/src/stats/stats.mk). Keep [textkit's cached keys](../../Dogfoods/textkit/src/order/sort.mk) and the existing `Slice.Search` and `PriorityQueue` interfaces. The trials below need no new public operation in `std`.

## Inputs and counters

Codex ran the probes on Windows 11 Pro x86-64, AMD Ryzen 7 9800X3D, with Mk 0.14.1 at `e1ee7112a`, LLVM 21.1.8, in the LLVM development profile. The tables count operations on these inputs. They make no elapsed-time claims.

The orderbook trials submitted the commands from [basic.csv](../../Dogfoods/orderbook/cases/data/basic.csv), [stops.csv](../../Dogfoods/orderbook/cases/data/stops.csv) and the seeded [synth-small](../../Dogfoods/orderbook/cases/synth-small.args) and [carriers-1](../../Dogfoods/orderbook/cases/carriers-1.args) cases to `book.Engine`. They read the final fill log after busts. The two generated feeds are synthetic application loads.

| Case | Commands | Fills | Replay checksum |
|---|---:|---:|---|
| basic | 20 | 8 | `e40a9c4c962129d6` |
| stops | 19 | 11 | `f659093feb9a3177` |
| synth-small, seed 5 | 3,000 | 1,126 | `919673a94c62e537` |
| carriers-1, seed 3 | 60,000 | 26,409 | `f4a12feeda5a1fcf` |

Pairs in the algorithm columns give **comparator calls / element writes**. A private instrumented copy of [pdqsort](../../std/core/core_sort.mk) counted each `raw.Write` and two writes per distinct-slot swap. For [driftsort](../../std/core/mem_drift.mk) the probe counted each copied element, including temporary moves through scratch. Counts exclude allocator zeroing, input preparation, local variables and index bookkeeping. The probes used the standard sort results as controls. Storage figures give payload bytes on this host unless marked otherwise. They exclude allocator metadata and arena chunk rounding.

## Price ranks and bounds

The report asks for three nearest-rank percentiles and the number of fills at or below the volume-weighted average price (VWAP). It never prints a sorted fill log. [RankPrices](../../Dogfoods/orderbook/src/stats/prices.mk) counts by tick for at least 64 fills when the nonnegative price span, including gaps, fits in at most one quarter of the fill count. It checks the range before sizing the table. The short-input cutoff avoids a range pass on small books. The density rule bounds zeroing and the cumulative scan even when many ticks have no trades.

| Case | Tick slots | Sort alone | One sorted price copy, bytes | Counts, bytes if used | Lower / upper index at VWAP |
|---|---:|---:|---:|---:|---:|
| basic | 251 | 23 / 21 | 64 | — | 3 / 3 |
| stops | 71 | 52 / 70 | 88 | — | 3 / 3 |
| synth-small | 14 | 5,936 / 9,768 | 9,008 | 112 | 507 / 586 |
| carriers-1 | 44 | 180,345 / 302,764 | 211,272 | 352 | 11,424 / 12,317 |

* **Integer sorting.** Expanding the histogram reproduced every sorted price, including duplicates. The report omits that expansion. Finding both endpoints took 2,250 and 52,816 price comparisons on the two dense inputs. Building the cumulative table took 1,140 and 26,453 writes, respectively, plus zeroing 14 and 44 slots. Three rank searches took 12 and 18 comparisons. An inclusive VWAP count needs only the bucket at the requested tick, with checks for a missing or out-of-range VWAP. A general integer sort would need to materialize all `n` outputs and define how equal-key records move.
* **Bounds.** On sorted prices, `Search` with `x < key` gives the lower bound and `x <= key` the upper bound. Each took 4, 4, 11 and 15 predicate calls in case order. Both answers matched linear counts. On cumulative counts the first bucket reaching a rank uses the same lower bound. New names would save no probes, copies or storage. The predicate also handles the reversed order in [Trades.Rank](../../Dogfoods/orderbook/src/book/trades.mk).
* **Limits.** Counting costs O(n + span) time and O(span) words. For short runs, negative ticks or widely separated prices, copy one price per fill and use `Sort` with its bounded O(n log n) fallback. Both paths request a single slice from the supplied arena and borrow the original fills read-only. On refusal the log is intact and the call can be retried. Equal prices contribute separate counts. There is no record ordering to preserve.

The two bounds delimit a run of equal prices. This works even for the largest representable key because the upper bound needs no successor.

```mk
// verdict: ok
export Main(sys: &System) {
    _ = sys
    key: i64 = 9_223_372_036_854_775_807
    prices: [4]i64 = [100, 101, key, key]
    lo := prices.Search(&key, fn(x: &i64, k: &i64): bool { return *x < *k })
    hi := prices.Search(&key, fn(x: &i64, k: &i64): bool { return *x <= *k })
    Assert(lo == 2 && hi == prices.Len())
}
```

## Bar totals and account ranks

An inclusive prefix scan is useful for the histogram. For bars the caller used only the last prefix of each chunk. In the four replays the prefix version copied and then rewrote 16, 22, 2,252 and 52,818 quantity slots in total, retaining one extra `i64` per fill. Summing during the high/low pass produced the same 1, 3, 5 and 53 bar volumes before the short-tail merge. Each task now reads one immutable chunk and writes one disjoint output bar. The report sizes the result before launching tasks. No per-fill scratch is needed, and the work is O(n). The input consists of full records, so using SIMD lane reductions on a contiguous quantity array would restore the copy.

Each account occurs once. A total order by descending bought-plus-sold volume and ascending account ID gives the same rows as sorting by account then stably by volume. The sum uses `u64` because a self-trade adds its quantity to both nonnegative `i64` sides.

| Case | Accounts | Two sorts | One sort |
|---|---:|---:|---:|
| basic | 8 | 37 / 35 | 21 / 21 |
| stops | 9 | 32 / 25 | 19 / 20 |
| synth-small | 64 | 775 / 711 | 366 / 271 |
| carriers-1 | 64 | 808 / 741 | 380 / 257 |

Rows are 32 bytes. The result reserves exactly the number of accounts after accumulation. The sort needs no allocator and has O(m log m) worst-case work on m rows. Searching for account rank r now inspects r rows on a hit or m on a miss, with no allocation. The previous `Has` then `Index` inspected 2r IDs on a hit after copying all m IDs. The result order depends only on the two sort keys. The comparison counts above depend on the map traversal in this build.

## Cached keys, stable merging and duplicate removal

The text trial ran `textkit sort --reverse --fold --key 1` with and without `--unique` on [words](../../Dogfoods/textkit/cases/data/words.txt), [encoding labels](../../Dogfoods/textkit/cases/data/whatwg/labels.txt) and [normalization source](../../Dogfoods/textkit/cases/data/norm-source.txt). It applied textkit's [KeyOf](../../Dogfoods/textkit/src/order/key.mk) once per line or twice per comparison, sorting 8-byte line indices stably in both trials. It also stably sorted two consecutive halves and merged them, taking the left index on ties. The final column counts writes to compact the merged indices in place, skipping self-copies.

| Input | Lines | Key extractions, repeated / cached | One sort | Two sorts plus merge | Distinct / compaction writes |
|---|---:|---:|---:|---:|---:|
| words | 11 | 80 / 11 | 40 / 39 | 29 / 29 | 7 / 4 |
| labels | 228 | 4,108 / 228 | 2,054 / 3,055 | 1,925 / 2,562 | 228 / 0 |
| normalization source | 4,090 | 40,134 / 4,090 | 20,067 / 25,689 | 21,047 / 26,547 | 1,423 / 1,352 |

* **Cache keys at ingestion.** The folded keys contained 61, 2,088 and 16,574 bytes before descriptors and allocation overhead. `mem.Counting` saw peak sort requests of 0, 0 and 32,720 bytes on the index sort and nothing live on return. These are index costs. The application owns complete lines and keys and already computes the key once. Its numeric conversion and memory budget also belong to the caller. A second cache would repeat that storage.
* **Defer merging.** The merge alone used 9, 227 and 4,082 comparisons, at most n − 1, and wrote n indices to a separate buffer. This needs another 88, 1,824 or 32,720 bytes for the destination. The application receives unsorted input. No caller here has two ready-made runs. Revisit when a consumer can supply runs or stream the result.
* **Emit the first of a run.** The compaction trial made n − 1 adjacent key-equality checks. The existing writer can skip duplicates as it emits, without moving any retained line or index. Both versions matched the application output line for line, including the first spelling of a folded tie. An owned-element compacting operation would also have to return or release each discarded value.

The index trials borrow all text. Their buffers live in the trial arena. The application frees a partial entry on a failed append, retains all earlier entries, falls back to `SortStableInPlace` if stable scratch is refused and frees every entry after output. These ownership rules allow a failed projection or allocation without losing a linear line.

## Heap construction and adjustment

The probe recorded accepted stop pushes, checks for triggered orders and actual pops in [Engine](../../Dogfoods/orderbook/src/book/engine.mk). A four-way model replayed both sides separately using the same signed price and arrival sequence as [PriorityQueue](../../std/coll/pqueue.mk). One variant appended arrivals between trigger checks, then rebuilt bottom-up whenever a batch had multiple entries. Another kept incremental pushes and sifted the last entry down on removal, stopping as soon as it fit. The existing pop sends the hole down first and adjusts upward. Every pop matched the engine and the remaining entries drained in sorted order. Counts exclude the verification drain and buffer growth.

| Case | Pushes / pops | Peak entries, buy / sell | Existing | Rebuild batches | Adjust downward |
|---|---:|---:|---:|---:|---:|
| basic | 2 / 2 | 1 / 1 | 0 / 2 | 0 / 2 | 0 / 2 |
| stops | 6 / 5 | 4 / 2 | 7 / 13 | 7 / 13 | 7 / 11 |
| synth-small | 257 / 110 | 81 / 77 | 1,356 / 862 | 3,043 / 902 | 1,521 / 814 |
| carriers-1 | 4,030 / 2,636 | 703 / 730 | 42,775 / 22,245 | 219,286 / 22,969 | 50,567 / 21,351 |

Building one heap per side from all 4,030 arrivals up front reduced construction from 5,689 / 5,719 to 5,120 / 5,412. That offline shape cannot deliver intermediate triggers. In the actual replay, 2,858 of 3,388 nonempty batches held a single arrival. Rebuilding is linear per batch and repeatedly revisits live stops. Downward adjustment saved writes at the cost of more comparisons. Keep the existing O(log n) heap operations. The sifts need O(1) temporary entries. Batching would also require keeping pending arrivals or hiding an unordered tail from readers. The application stores plain handles and never adjusts an arbitrary slot. The queue grows before taking an element, so a refused push leaves ownership with the caller.

## Checks

Run the [named regression tests](../../Dogfoods/orderbook/src/stats/tests_sequences.mk) from the repository root.

```sh
mk test --strict --run "replay sequences" Dogfoods/orderbook
```

The tests use independent rank inequalities, full bar contents, a large self-trade and refused arena requests. A dense 8,192-fill report's rank table and 16 bars fit in the first chunk with all growth disabled. A larger table and the sparse fallback each encounter a deliberate refusal and succeed on retry. The changed application was checked against the tracked output bytes, diagnostics and exit codes for basic, basic-json, stops, stops-trace, synth-small, carriers-1, carriers-16, band, band-full, account-missing, rejects and compact in LLVM development, native development and release builds.
