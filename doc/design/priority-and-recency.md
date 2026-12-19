# Repeated priority changes and cache eviction

Keep the [priority queue](../std/coll.md#removing-cancelled-jobs) and sweep cancelled jobs in batches. Use two deadlines in Raft. Leave cache eviction with each caller. The trials below count operations and storage. They establish no elapsed-time ranking.

The replay drivers used Mk 0.14.1 at `e1ee7112a02a`, the development profile, LLVM 21.1.8 and Windows x86-64 on a Ryzen 7 9800X3D. They checked the decisions against the original callers and counted work separately from the checks.

## Timers and stop orders

The drivers recorded scheduling, cancellation and pop decisions from [Raft](../../Dogfoods/raft/src/raft/node.mk) and the [matching engine](../../Dogfoods/orderbook/src/book/engine.mk). They replayed 24-byte entries in three ways. The original heap skips obsolete entries at pop. An indexed four-way heap keeps positions in a [generational pool](../../std/mem/pool.mk) and checks a queue identity before using a handle. A third run sweeps the original heap when dead handles outnumber live ones by more than eight.

Each cell lists **original / indexed / swept**. Peak entries are per node or side. Comparisons count ordering calls across all queues. Bytes sum the peaks of separate queue arenas over `mem.Counting`, including arena chunks and outgrown buffers. The counts exclude caller data, queue headers and the caller's 16-byte indexed handles. An equal chunk count can hide a difference in occupancy.

| Input | Peak entries | Comparisons | Arena bytes |
|---|---:|---:|---:|
| Raft seed 7, partitions and 5% loss | 26 / 2 / — | 1,966 / 41 / — | 20,480 / 20,480 / — |
| Raft seed 47, 5 nodes, 4 clients × 16 operations, partitions, 40% duplicates and 15% loss | 129 / 2 / — | 6,258 / 68 / — | 26,640 / 20,480 / — |
| Orderbook, 3,000 commands, seed 5 | 81 / 60 / 81 | 1,356 / 1,327 / 1,356 | 8,192 / 24,576 / 8,192 |
| Orderbook, 100,000 commands, seed 5 | 1,009 / 727 / 1,009 | 82,823 / 78,528 / 82,823 | 94,304 / 516,096 / 94,304 |
| Orderbook, 97 buy stops, 16,384 amendments across nine prices, then a crossing trade | 16,481 / 97 / 201 | 340,189 / 53,716 / 39,275 | 1,570,944 / 28,672 / 10,256 |

Raft seed 47 replaced 784 of 871 scheduled deadlines. One election deadline and one leader heartbeat occupy two `i64` fields per node. Resetting either takes constant work and no allocation. Stepping down disables the heartbeat.

The indexed heap returns the previous entry on replacement or removal and rejects stale or foreign handles. It needs O(log n) work to change a priority, O(1) to peek and extra space for positions and handles. Both clients already know which entries are current. The seeded book runs required no sweeps. On the amendment run 156 sweeps made 31,356 liveness checks and removed 16,380 stale handles. Each sweep takes O(n) work, charged to the discarded half of the queue. Capacity stays at its high-water mark. Trigger price and arrival number break ties even after rebuilding.

## Recency by slot

The trial linked dense slots with two 16-bit indices and two endpoints. Index zero marks an end, limiting this layout to 65,535 slots. The caller chooses a victim, prepares the incoming value before unlinking it, and takes the displaced value. Only the caller can close a statement, account for bytes or decide whether a slot is eligible. The index neither owns resources nor allocates on a touch.

Victim visits count candidate slots inspected by **scan / links**, excluding the common search for a free slot. Maintenance counts **timestamp writes / link reads plus writes**. These are source operations of different widths. Lookup visits are common to both layouts.

| Workload | Peak / capacity | Lookup visits | Victim visits | Maintenance |
|---|---:|---:|---:|---:|
| [Edgecache eviction plan](../../Dogfoods/edgecache/cases/plans/evict.txt) | 2 / 16 | 236 | 64 / 4 | 8 / 142 |
| Edgecache, 32 rotating keys then byte-limit changes and expiry | 16 / 16 | 12,201 | 4,064 / 254 | 257 / 3,888 |
| [SQLite](../../kits/sqlite/tests_sqlite_cache.mk), 80 distinct texts then 40 held at once | 32 / 32 | 3,808 | 2,816 / 336 | 224 / 1,136 |
| SQLite, 16 held while 32 other texts rotate | 32 / 32 | 8,672 | 7,680 / 4,080 | 544 / 3,136 |
| [PG](../../kits/pg/stmt_cache.mk), six pipeline inserts | 2 / 2 | 9 | 8 / 4 | 12 / 108 |
| PG, eight hot texts | 8 / 128 | 18,424 | 0 / 0 | 8,192 / 45,032 |
| PG, one fresh text every 32 calls after filling | 128 / 128 | 59,822 | 32,000 / 250 | 8,192 / 50,000 |
| PG, one fresh text every 16 calls after filling | 128 / 128 | 73,352 | 63,488 / 496 | 8,192 / 51,353 |

The PG default runs made 4,096 calls. Preview and commit each inspect the victim. At one fresh text in 32 the saved visits fell short of the extra link operations. At one in 16 they exceeded them. PG also moves the last slot on removal, so the links must follow it. Fixed links cost 516 bytes at 128 slots, even for eight hot texts. PG's clock and timestamps cost 8 bytes plus 8 per allocated slot and its limit is configurable.

The SQLite rows model [the connection's scan](../../std/db/sqlite/stmtcache.mk) at checkout. Pinned slots can still require a full walk, including eight uncached statements in the 40-holder case. Links cost 132 bytes against 264 bytes of timestamps. For edgecache the figures are 68 and 128 bytes. Its stored plans peaked at two entries and still need key and expiry scans. These results support keeping the dense scans. A future PG-specific trial should measure the miss distribution and the cost of maintaining links under slot moves before changing the cache.

## Regression checks

```sh
mk test --strict --run PriorityQueue.Sweep --std std.coll
mk test --strict --run "Raft deadlines" Dogfoods/raft
mk test --strict --run "waiting stops" Dogfoods/orderbook
mk test --strict --run "PG-StmtCache bounded" kits/pg
mk test --strict --run "more texts than the cache keeps" kits/sqlite
```
