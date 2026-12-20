# orderbook

A limit order book matching engine. It replays a market-data feed, or a synthetic market of any size, through price-time priority matching and reports the book, the trades and statistics as text tables, JSON and CSV. It shows Mk's collections (B-trees, deques, priority queues, pools), CSV and JSON code generation, a memory budget and crash-safe file saves.

## Running it

From the program's folder:

```
cd Dogfoods/orderbook
mk run -- replay cases/data/basic.csv --quiet --band 99.00:101.00 --account 1
```

```text
commands 20 fills 8 checksum e40a9c4c962129d6
account 1 ranks 1 of 8 by volume
```

Without `--quiet`, `replay` prints the full report: counts, VWAP and percentiles, the depth table, the largest and most recent fills, and bars.

```
orderbook replay [options] FEED
orderbook replay [options] --synth N [--seed S]
orderbook synth --synth N [--seed S]
orderbook --help
```

- `replay FEED` replays a feed file; `--synth N --seed S` replays N synthetic commands instead.
- `synth` writes the synthetic feed as CSV.
- `--book PATH` loads an opening book, `--book-out PATH` writes the book before the close in the same format, so one session's closing book opens the next, and `--fills PATH` writes every fill; `-` is standard output.
- `--memory-limit` caps the engine's heap. `orderbook --help` lists every option and the file formats.

Exit status: 0 done, 1 an `--account` that did not trade, 2 a bad command line, 3 a bad feed or book record (`path:line: field N (name) is not valid`), 4 a file that cannot be read or written, 5 out of memory.

### The feed

RFC 4180 CSV, one command per record. A record whose first field starts with `#` is a comment. Prices have up to 15 unsigned whole digits and at most two fractional digits. The feed uses `std.decimal` to turn a price such as `101.5` into 10,150 ticks exactly. The result must be below 10^15 ticks. The book rejects a zero price.

```
N,ts,acct/serial,B|S,qty,price            limit order
M,ts,acct/serial,B|S,qty                  market order
S,ts,acct/serial,B|S,qty,stop             stop order
T,ts,acct/serial,B|S,qty,stop,limit       stop-limit order
C,ts,acct/serial                          cancel
A,ts,acct/serial,qty,price                amend: new size and price
H,ts,acct                                 halt an account
R,ts,acct                                 resume an account
X,ts                                      bust the last trade
```

### Matching rules

- A limit order trades against the best opposite prices while they cross its limit, oldest order first at each price, at the resting order's price; the rest of it rests.
- A market order's remainder is cancelled; one that finds nothing is refused.
- A stop becomes a market order (`S`) or a limit order (`T`) when the last trade reaches its stop price, and runs before the next feed command; one already reached when it arrives runs at once.
- An amend is a new arrival: it loses its place in the queue.
- A halted account's new orders are refused.
- A bust reverses the last trade's record (log, tape, ranking, volume), not the orders.

## Design

- Orders live in a `mem.Pool` named by `mem.Handle`, with live flags in a `coll.Bitset`. Each side of the book is a `coll.HeapBTree` of price levels whose queues are `coll.HeapDeque`s, so the first key is the best price and the front of its queue the oldest order.
- `First` finds the best price. `Ensure` finds or opens a price level in one descent and also updates the volume at a trade price. Price and volume queries use `RangeInclusive` so both ticks count even at the largest price.
- Stop orders wait in two `coll.PriorityQueue`s, ordered by trigger price and then arrival. Cancellation and amendment leave old handles behind. When dead handles outnumber live stops by more than eight on either side, `Sweep` checks each handle against the order store and rebuilds that queue in place. The entry count on each side stays at most twice its waiting stops plus eight. The buffer keeps its high-water capacity. A `coll.Deque` runs triggered stops before the next feed command.
- Prices are integer ticks of 0.01, so no fill rounds. A checksum folds every fill, bust, refusal and the final book through FNV-1a, and is the same on every target and profile.
- To report the busiest prices, the engine keeps up to twice the requested number of rows. At each cut, `SelectNth` puts the last qualifying row in place. The engine can then pass over quieter prices. `TopK` orders the final prefix by traded volume, with lower prices first on ties. The report asks for three rows.
- The book file's rows use `gen csv.Codec` and the JSON report `gen json.Codec`. Both formats stream through `fs.StageAtomic` with a 64 KiB buffer released after each save. Each output gets its own exclusive temporary file beside the destination. A failure before rename leaves the old file intact. If the directory sync fails after rename, orderbook reports that the file was saved and exits with status 4.
- The engine's heap comes through a `mem.Counting`, over a `mem.Fixed` when `--memory-limit` is given. After the replay, each bar task reads its own run of fills and writes one result through `ChunksMut`. A final bar shorter than half the requested width joins the preceding bar.
- For at least 64 fills and at least four fills per tick on average across the price range, the report finds percentiles by searching cumulative fill counts. For other inputs it sorts a copy of the prices. Each account has one row, ordered by total volume descending and account number ascending. `--account` scans those rows once. See the [sequence algorithm trials](../../doc/design/sequence-algorithms.md).

## Limits

- One instrument per replay.
- A comment is a CSV record too, so a `"` in it must be inside a quoted field.
- A feed field is at most 256 bytes and a record at most 64 fields; a book tag is at most 4 KiB. Tags come only from the opening book: the feed format has no tag column.
- Timestamps are taken as given: the feed's order is the event order.
- The synthetic market is a load generator, not a model of any real market.

## Tests

The cases in `cases/` cover the matching rules, every refusal, malformed CSV feeds and books, missing and unwritable files, a memory budget, a million-order replay, and saves under simulated crashes and full disks (`mk test --sim`). A client ledger built with `mem.DomainPool` and `coll.IndexMap` checks the sequence and quantity of every fill after four pool sweeps of amendments. The test bounds peak heap use on each side of the book and checks that the engine releases every allocation. Run them from the repository root with `go run ./tools/dogfood run -only orderbook`.

## Section 18 lines

The standard-library lines this program uses, as `doc/reference.md` lists them; `go run ./tools/dogfood cover` reads this block.

```
nosuspend noalloc noblock nopanic nocallback nocollect Slice[T].Len(&self): int
Slice[T].Get(&self, i: int): ?&T
Slice[T].GetMut(mut self, i: int): ?mut T
Slice[T].Partition(mut self, const keep: fn(&T): bool): int
Slice[T].SelectNth(mut self, i: int, const less: fn(&T, &T): bool): bool
Slice[T].TopK(mut self, k: int, const less: fn(&T, &T): bool): int
Slice[T].Sort(mut self, const less: fn(&T, &T): bool)
Slice[T].SortStable(mut self, a: &Alloc, const less: fn(&T, &T): bool): OutOfMemory!void
Slice[T].Search[K](&self, key: &K, const less: fn(&T, &K): bool): int
Slice[T].Reverse(mut self)
Slice[T].Fill(mut self, x: T into self)
Slice[T].CopyFrom(mut self, src: []T) *src into self
Slice[T].Index(&self, x: &T): ?int
Slice[T].SplitAt(mut self, i: int): (left: mut []T, right: mut []T) from self
Slice[T].GetPair(mut self, i: int, j: int): ?(a: mut T, b: mut T) from self
Slice[T].Chunks(&self, n: int): Chunks[T] from self
Slice[T].ChunksMut(mut self, n: int): ChunksMut[T] from self
Chunks[T].Next(mut self): ?[]T from self.xs
ChunksMut[T].Next(mut self): ?mut []T from self.ptr
List[T].Truncate(mut self, n: int)
List[T].Resize(mut self, n: int, x: T into self): OutOfMemory!void
List[T].WithCapacity(a: &Arena, n: int): OutOfMemory!List[T]
List[T].Cap(&self): int
List[T].ShrinkToFit(mut self)
Map[K, V].New(a: &Arena): Map[K, V]
Map[K, V].NewKeyed(a: &Arena, key: HashKey): Map[K, V]
Map[K, V].Get(&self, k: &K): ?&V
Map[K, V].GetMut(mut self, k: &K): ?mut V
Map[K, V].Set(mut self, k: K into self, v: V into self): OutOfMemory!void
Map[K, V].Replace(mut self, k: K into self, v: V into self): OutOfMemory!?V
Map[K, V].Ensure(mut self, k: K into self, v: V into self): OutOfMemory!mut V from self
Map[K, V].Has(&self, k: &K): bool
Map[K, V].Remove(mut self, k: &K): ?V
Map[K, V].Len(&self): int
Map[K, V].Iter(&self): MapIter[K, V]
MapIter[K, V].Next(mut self): ?(key: &K, value: &V) from self.map
Set[T].New(a: &Arena): Set[T]
Set[T].NewKeyed(a: &Arena, key: HashKey): Set[T]
Set[T].Add(mut self, x: T into self): OutOfMemory!bool
Set[T].Has(&self, x: &T): bool
Set[T].Remove(mut self, x: &T): bool
HeapList[T].New(a: &Alloc): HeapList[T]
HeapList[T].Push(mut self, a: &Alloc, x: T into self): OutOfMemory!void
HeapList[T].Pop(mut self): ?T
HeapList[T].Len(&self): int
HeapList[T].Remove(mut self, i: int): T
HeapList[T].Insert(mut self, a: &Alloc, i: int, x: T into self): OutOfMemory!void
HeapList[T].Clear(mut self)
HeapList[T].FreeEmpty(self, a: &Alloc)
HeapList[T].Free(self, a: &Alloc)
Box[T].New(a: &Alloc, x: T): OutOfMemory!Box[T] from a, x
Box[T].Ref(&self): &T
Box[T].Mut(mut self): mut T
Box[T].Take(self, a: &Alloc): T
Box[T].Free(self, a: &Alloc)
Print[A: Fields[Format] + Plain](w: mut Writer, const f: str, args: A): WriteError!void
HashKey.Of(k0: u64, k1: u64): HashKey
// std.decimal, Provisional
decimal.Parse(s: str): Syntax|InvalidScale|Overflow!Decimal
Decimal.Coefficient(self): i64
Decimal.Scale(self): int
Decimal.Rescale(self, scale: int, mode: Rounding): InvalidScale|Overflow|Inexact!Decimal
// std.fs
fs.StageAtomic(a: &Arena, io: Io, path: str, buf: mut []u8): fs.Error|OutOfMemory!StagedFile from a, path, buf
StagedFile.Writer(mut self): Writer from self
StagedFile.Commit(self): CommitResult
StagedFile.Abandon(self)
enum CommitResult {
// std.mem
Counting.New(inner: &Alloc): Counting
Counting.Alloc(&self): &Alloc from self
Counting.Bytes(&self): int
Counting.Live(&self): int
Counting.Peak(&self): int
Failing.New(inner: &Alloc, at: int): Failing
Failing.NewFrom(inner: &Alloc, at: int): Failing
Failing.Alloc(&self): &Alloc from self
Failing.Requests(&self): int
Failing.Failed(&self): int
Pool[T].New(a: &Arena): Pool[T]
Pool[T].Add(mut self, x: T into self): OutOfMemory!Handle[T]
Pool[T].Get(&self, h: Handle[T]): ?&T
Pool[T].GetMut(mut self, h: Handle[T]): ?mut T
Pool[T].Free(mut self, h: Handle[T]): bool
nosuspend noalloc noblock nopanic nocallback nocollect Pool[T].Len(&self): int
Pool[T].Iter(&self): PoolIter[T] from self
PoolIter[T].Next(mut self): ?(handle: Handle[T], value: &T) from self.pool
Pool[T].Sweep(mut self, const keep: fn(Handle[T], &T): bool): int
Pool[T].GetPair(mut self, h: Handle[T], k: Handle[T]): ?(a: mut T, b: mut T) from self
// std.coll
*
// std.csv. Records, Record, Options and Error below are csv.Records, csv.Record, csv.Options and csv.Error
error Quote(line: i64, column: int)
error TooLarge(line: i64)
type Error = Quote | TooLarge | ReadError
Records.New(r: mut Reader, buf: mut []u8, o: &Options): Records from r, buf
Records.Next(mut self): csv.Error!?Record from self
Record.Len(&self): int
Record.Field(&self, i: int): ?str from self
Record.Line(&self): i64
csv.WriteRecord(w: mut Writer, values: []str, o: &Options): WriteError!void
csv.Codec(g: mut Gen, t: Type)
struct Options {
// std.json. DomValue, DomMember, Decoder, DecodeOptions and Error below are json.DomValue, json.DomMember, json.Decoder, json.DecodeOptions and json.Error
json.Codec(g: mut Gen, t: Type)
interface Json {
```
