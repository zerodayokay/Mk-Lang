# Depot

Depot compares a warehouse plan with a scanner export. Run it from this folder. Keep each list in a separate quoted argument. Repeated bin numbers mean additional units.

```sh
mk run -- count "1 3 3 7" "3 2 7 2"
```

```text
matched 2 short 2 extra 2
bin 1 adjust 1
bin 2 adjust -2
bin 3 adjust 1
```

A positive adjustment is a shortage. A negative adjustment is an overage. The report is in bin order. Use `fill` with the same arguments to keep the original order of outstanding requests.

## Audit a scanner batch

```sh
mk run -- audit "10 255 512 4095" once
```

```text
sum 4872 requests 2 fallback 1 retried 1 stopped 0 peak 12
```

The scanner encodes each bin as two bytes. The audit starts from an
empty 32 KiB heap and refuses each request in turn. A failed resize can
succeed by allocating another buffer (`fallback`). Otherwise the scanner
starts over (`retried`). In `persistent` mode every later allocation also
fails, so the scanner records a stopped batch after the second attempt.
`peak` is the highest number of live bytes across the runs, including
the last scan with all requests granted.

## Commands

| Command | First list | Second list | Result |
| --- | --- | --- | --- |
| `count` | Plan | Scan | Totals and adjustments |
| `bins` | Plan | Scan | Unique locations, overlap, scan span and bins to revisit |
| `labels` | Expected labels | Scanned labels | Byte length, label and adjustment in byte order |
| `fill` | Orders | Deliveries | Filled and unfilled units in first request order |
| `load` | Stops | One weight per stop | Cumulative boxes and weight left on the truck |
| `restock` | Quantities by zero-based bin | Target and maximum stops | Lowest stocks first, ties by bin |
| `pick` | Pending bins | Closed bins | First eight available picks in aisle order, oldest of the last three and remaining work |
| `bands` | Stops | Lower bound, boundary and upper bound | Cost inside the inclusive service area, plus unique stops outside |
| `route` | Planned path | Observed path | Distance before and after a pass of adjacent exchanges |
| `dock` | Inbound durations | Outbound durations | Departure ticks after each lane rotates its lead job to the back |
| `close` | Pallet weights | Zero-based tickets | Dispatch totals, duplicates and retained weight |
| `balance` | Pallet weights | Two to four distinct zero-based tickets | Equalized load, extra units assigned in ticket order |
| `append` | Existing scan | Additional scan | Old, added and combined sums, plus encoded size |
| `audit` | Scan | `once` or `persistent` | Count each outcome when storage requests fail in turn |
| `buffer` | Scan | Local bytes and refusal index | Local fit and retries after a single or persistent refusal |

Numeric lists contain up to 4,096 integers from 0 through 4,095. Use `-` for an empty numeric list. Labels are case-sensitive words in up to 32,768 bytes per list. The scanner buffer accepts 0 through 2,048 bytes. Refusals count allocations and growth requests from zero. A retry value of 0 means success on the first attempt, 1 means a successful retry and 2 means both attempts failed.

## Cost model and ownership

- Each distinct stop below the boundary costs two travel ticks plus one per unit. At the boundary those costs are three and four. Above it they are six and eight.
- A route starts and ends at dock zero. Skip a redundant first visit to zero. Keep a pair in place on an equal distance. Each step takes two ticks, with three for loading, two for unloading and one per pick. The spill flags show when the framed walk exceeded eight inline stops. Each nonempty loading lane costs one setup tick.
- A ticket can be dispatched once. An empty ticket cancels. At closing, unused empty pallets return to storage and single units go to repacking. The opening balance equals shipped, held and repacked weight.
- Each process routes temporary collections through a 16 MiB limit and checks that all bytes return. The two immutable manifests use the process heap separately. The combined scan is at most 16 KiB of little-endian words. Depot checks the arena reservation before publishing it.
- A bad command or input returns 2. Allocation failure returns 3. Output failure returns 4. The program writes only to standard output and standard error.

Run `mk test --run depot` for the route and input-boundary checks. From the repository root run `go run ./tools/dogfood run -only depot -profile dev,release` for the command cases.

## Section 18 lines

```text
// prelude
struct System {
System.Print[A: Fields[Format] + Plain](&self, const f: str, args: A): WriteError!void
System.PrintErr[A: Fields[Format] + Plain](&self, const f: str, args: A): WriteError!void
nosuspend noalloc noblock nopanic nocallback nocollect str.Len(self): int
nosuspend noalloc noblock nopanic nocallback nocollect str.AsBytes(self): []u8
str.Words(self): Words
str.ParseInt(self): ParseError!i64
Words.Next(mut self): ?str from self.text
nosuspend noalloc noblock nopanic nocallback nocollect Slice[T].Len(&self): int
Slice[T].TopK(mut self, k: int, const less: fn(&T, &T): bool): int
Slice[T].Sort(mut self, const less: fn(&T, &T): bool)
Slice[T].GetManyMut3(mut self, i: int, j: int, k: int): ?(a: mut T, b: mut T, c: mut T) from self
Slice[T].GetManyMut[const N: int](mut self, idx: [N]int): ?[N]mut T from self
Slice[T].IterMut(mut self): SliceIterMut[T] from self
SliceIterMut[T].Next(mut self): ?mut T from self.ptr
List[T].New(a: &Arena): List[T]
List[T].Push(mut self, x: T into self): OutOfMemory!void
List[T].Len(&self): int
List[T].Done(self): mut []T
List[T].WithCapacity(a: &Arena, n: int): OutOfMemory!List[T]
List[T].Cap(&self): int
List[T].Reserve(mut self, n: int): OutOfMemory!void
Map[K, V].Entry(mut self, k: &K): MapEntry[K, V] from self, k
Map[K, V].KeyHash(&self, k: &K): u64
Map[K, V].GetHashed(&self, hash: u64, k: &K): ?&V
Map[K, V].Len(&self): int
Map[K, V].Iter(&self): MapIter[K, V]
Map[K, V].IterMut(mut self): MapIterMut[K, V] from self
Map[K, V].WithCapacity(a: &Arena, n: int): OutOfMemory!Map[K, V]
Map[K, V].Cap(&self): int
Map[K, V].Reserve(mut self, n: int): OutOfMemory!void
Map[K, V].ShrinkToFit(mut self)
Map[K, V].Clear(mut self)
MapIter[K, V].Next(mut self): ?(key: &K, value: &V) from self.map
MapIterMut[K, V].Next(mut self): ?(key: &K, value: mut V) from self.map
MapEntry[K, V].Found(&self): bool
MapEntry[K, V].Value(mut self): ?mut V from self
MapEntry[K, V].Insert(mut self, k: K into self, v: V into self): OutOfMemory!mut V from self
Set[T].Add(mut self, x: T into self): OutOfMemory!bool
Set[T].Has(&self, x: &T): bool
Set[T].Len(&self): int
Set[T].Iter(&self): SetIter[T]
SetIter[T].Next(mut self): ?&T from self.t
Set[T].WithCapacity(a: &Arena, n: int): OutOfMemory!Set[T]
Set[T].Cap(&self): int
Set[T].Reserve(mut self, n: int): OutOfMemory!void
Set[T].ShrinkToFit(mut self)
Set[T].Clear(mut self)
Text.New(a: &Arena): Text
Text.Push(mut self, s: str): OutOfMemory!void
Text.PushChar(mut self, c: char): OutOfMemory!void
Text.Str(&self): str
Text.Len(&self): int
Text.Clear(mut self)
Text.Writer(mut self): Writer
HeapList[T].New(a: &Alloc): HeapList[T]
HeapList[T].Push(mut self, a: &Alloc, x: T into self): OutOfMemory!void
HeapList[T].Len(&self): int
HeapList[T].SwapRemove(mut self, i: int): T
HeapList[T].Truncate(mut self, n: int)
HeapList[T].Resize(mut self, a: &Alloc, n: int, x: T into self): OutOfMemory!void
HeapList[T].Cap(&self): int
HeapList[T].Reserve(mut self, a: &Alloc, n: int): OutOfMemory!void
HeapList[T].ShrinkToFit(mut self, a: &Alloc)
HeapList[T].Free(self, a: &Alloc)
HeapMap[K, V].GetMut(mut self, k: &K): ?mut V
HeapMap[K, V].Has(&self, k: &K): bool
HeapMap[K, V].Entry(mut self, k: &K): HeapMapEntry[K, V] from self, k
HeapMap[K, V].KeyHash(&self, k: &K): u64
HeapMap[K, V].GetHashed(&self, hash: u64, k: &K): ?&V
HeapMapEntry[K, V].Found(&self): bool
HeapMapEntry[K, V].Value(mut self): ?mut V from self
HeapMapEntry[K, V].Insert(mut self, a: &Alloc, k: K into self, v: V into self): OutOfMemory!mut V from self
HeapMap[K, V].Len(&self): int
HeapMap[K, V].Iter(&self): MapIter[K, V]
HeapMap[K, V].IterMut(mut self): MapIterMut[K, V] from self
HeapMap[K, V].WithCapacity(a: &Alloc, n: int): OutOfMemory!HeapMap[K, V]
HeapMap[K, V].Cap(&self): int
HeapMap[K, V].Reserve(mut self, a: &Alloc, n: int): OutOfMemory!void
HeapMap[K, V].ShrinkToFit(mut self, a: &Alloc)
HeapMap[K, V].Clear(mut self)
HeapMap[K, V].Free(self, a: &Alloc)
TextMap[V].Has(&self, k: str): bool
TextMap[V].Entry(mut self, k: str): TextMapEntry[V] from self, k
TextMap[V].KeyHash(&self, k: str): u64
TextMap[V].GetHashed(&self, hash: u64, k: str): ?&V
TextMapEntry[V].Found(&self): bool
TextMapEntry[V].Value(mut self): ?mut V from self
TextMapEntry[V].Insert(mut self, a: &Alloc, v: V into self): OutOfMemory!mut V from self
TextMap[V].Len(&self): int
TextMap[V].Iter(&self): TextMapIter[V]
TextMap[V].IterMut(mut self): TextMapIterMut[V] from self
TextMap[V].WithCapacity(a: &Alloc, n: int): OutOfMemory!TextMap[V]
TextMap[V].Cap(&self): int
TextMap[V].Reserve(mut self, a: &Alloc, n: int): OutOfMemory!void
TextMap[V].ShrinkToFit(mut self, a: &Alloc)
TextMap[V].Clear(mut self, a: &Alloc)
TextMapIter[V].Next(mut self): ?(key: str, value: &V) from self.map
TextMapIterMut[V].Next(mut self): ?(key: str, value: mut V) from self.map
TextMap[V].Free(self, a: &Alloc)
Arena.NewIn(a: &Alloc): OutOfMemory!Arena from a
Arena.Slice[T](&self, n: int): OutOfMemory!mut []T
Arena.Dup(&self, s: str): OutOfMemory!str from self
Arena.Free(self) ends self
Heap.Alloc(&self): &Alloc
Print[A: Fields[Format] + Plain](w: mut Writer, const f: str, args: A): WriteError!void
Swap[T](a: mut T, b: mut T) *a into b, *b into a
Writer.Flush(mut self): WriteError!void
interface Free {
HashKey.Of(k0: u64, k1: u64): HashKey
interface Slice[T] {
struct Cell[T: Plain] {
Cell[T].New(x: T): Cell[T]
Cell[T].Load(&self): T
Cell[T].Store(&self, x: T into self)

// std.mem
mut view struct FixedHeap {
FixedHeap.New(buf: mut []u8): FixedHeap
FixedHeap.Alloc(&self): &Alloc from self
FixedHeap.Reset(mut self) ends self
mut view struct Fallback {
Fallback.New(inner: &Alloc, buf: mut []u8): Fallback from inner, buf
Fallback.Alloc(&self): &Alloc from self
Fallback.Reset(mut self) ends self
mut view struct Counting {
Counting.New(inner: &Alloc): Counting
Counting.Alloc(&self): &Alloc from self
Counting.Bytes(&self): int
Counting.Live(&self): int
Counting.Totals(&self): (alloc_requests: int, grow_requests: int, granted_bytes: int)
mut view struct Limit {
Limit.New(inner: &Alloc, max: int): Limit
Limit.Alloc(&self): &Alloc from self
Limit.Bytes(&self): int
Limit.Left(&self): int
mut view struct Failing {
Failing.New(inner: &Alloc, at: int): Failing
Failing.NewFrom(inner: &Alloc, at: int): Failing
Failing.Alloc(&self): &Alloc from self
Failing.Requests(&self): int
Failing.Failed(&self): int
Pool[T].New(a: &Arena): Pool[T]
Pool[T].Add(mut self, x: T into self): OutOfMemory!Handle[T]
Pool[T].Get(&self, h: Handle[T]): ?&T
nosuspend noalloc noblock nopanic nocallback nocollect Pool[T].Len(&self): int
Pool[T].Iter(&self): PoolIter[T] from self
PoolIter[T].Next(mut self): ?(handle: Handle[T], value: &T) from self.pool
Pool[T].GetPair(mut self, h: Handle[T], k: Handle[T]): ?(a: mut T, b: mut T) from self
Pool[T].GetManyMut3(mut self, h: Handle[T], k: Handle[T], m: Handle[T]): ?(a: mut T, b: mut T, c: mut T) from self
Pool[T].GetManyMut[const N: int](mut self, handles: [N]Handle[T]): ?[N]mut T from self
struct DomainHandle[D, T] {
view struct DomainPool[D, T: Plain] {
DomainPool[D, T].New(a: &Arena): DomainPool[D, T]
DomainPool[D, T].Add(mut self, value: T into self): OutOfMemory!DomainHandle[D, T]
DomainPool[D, T].Get(&self, h: DomainHandle[D, T]): ?&T
DomainPool[D, T].GetMut(mut self, h: DomainHandle[D, T]): ?mut T
DomainPool[D, T].Free(mut self, h: DomainHandle[D, T]): bool
nosuspend noalloc DomainPool[D, T].Len(&self): int
enum Completion[T, E] {
linear struct Outcome[T, E] {
nosuspend noalloc Outcome[T, E].New(result: Completion[T, E]): Outcome[T, E] from result
nosuspend noalloc Outcome[T, E].Take(self): Completion[T, E] from self
HeapPool[T].New(a: &Alloc): HeapPool[T]
HeapPool[T].Add(mut self, a: &Alloc, x: T into self): OutOfMemory!Handle[T]
HeapPool[T].Get(&self, h: Handle[T]): ?&T
HeapPool[T].GetMut(mut self, h: Handle[T]): ?mut T
HeapPool[T].GetPair(mut self, h: Handle[T], k: Handle[T]): ?(a: mut T, b: mut T) from self
HeapPool[T].GetManyMut3(mut self, h: Handle[T], k: Handle[T], m: Handle[T]): ?(a: mut T, b: mut T, c: mut T) from self
HeapPool[T].GetManyMut[const N: int](mut self, handles: [N]Handle[T]): ?[N]mut T from self
HeapPool[T].Take(mut self, h: Handle[T]): ?T
HeapPool[T].Replace(mut self, h: Handle[T], x: T into self): (ok: bool, value: T)
HeapPool[T].FreeWith(mut self, h: Handle[T], const release: fn(T)): bool
HeapPool[T].Remove(mut self, h: Handle[T]): bool
HeapPool[T].Len(&self): int
HeapPool[T].Iter(&self): HeapPoolIter[T] from self
HeapPool[T].IterMut(mut self): HeapPoolIterMut[T] from self
HeapPoolIter[T].Next(mut self): ?(handle: Handle[T], value: &T) from self.pool
HeapPoolIterMut[T].Next(mut self): ?(handle: Handle[T], value: mut T) from self.pool
HeapPool[T].Sweep(mut self, const keep: fn(Handle[T], &T): bool): int
HeapPool[T].SweepWith(mut self, const keep: fn(Handle[T], &T): bool, const release: fn(T)): int
HeapPool[T].Free(self, a: &Alloc)
HeapPool[T].FreeEmpty(self, a: &Alloc)
HeapPool[T].FreeEach(self, a: &Alloc, const release: fn(T))
FrozenArena[Root].New[C, E](h: &Heap, ctx: mut C, const build: fn(a: &Arena into a, ctx: mut C): E!Root from a): E|OutOfMemory!FrozenArena[Root]
FrozenArena[Root].Next[C, E](&self, ctx: mut C, const build: fn(a: &Arena into a, v: &Root, ctx: mut C): E!Root from a): E|OutOfMemory!FrozenArena[Root]
FrozenArena[Root].Clone(&self): FrozenArena[Root]
FrozenArena[Root].With[S, C](&self, side: S, ctx: mut C, const f: fn(v: &Root, side: S, ctx: mut C) *ctx into ctx) *ctx into ctx
FrozenArena[Root].WithView[A, U: Plain, S, C](&self, arg: A, const make: fn(v: &Root, arg: A): U from v, arg, side: S, ctx: mut C, const f: fn(u: &U, side: S, ctx: mut C) *ctx into ctx) *ctx into ctx
FrozenArena[Root].Free(self): bool
FrozenArena[Root].HeldBy(&self, block: fn(int, int): int): int
FrozenArena[Root].HeldForSlice(n: int, block: fn(int, int): int): int

// std.coll
SmallList[T, N].New(a: &Arena): SmallList[T, N]
SmallList[T, N].Push(mut self, x: T into self): OutOfMemory!void
SmallList[T, N].Get(&self, i: int): ?&T
SmallList[T, N].GetMut(mut self, i: int): ?mut T
SmallList[T, N].Set(mut self, i: int, x: T into self)
SmallList[T, N].Insert(mut self, i: int, x: T into self): OutOfMemory!void
SmallList[T, N].Remove(mut self, i: int): T
SmallList[T, N].Extend(mut self, xs: []T): OutOfMemory!void *xs into self
SmallList[T, N].Len(&self): int
SmallList[T, N].Cap(&self): int
SmallList[T, N].IsSpilled(&self): bool
SmallList[T, N].AsSlice(&self): []T from self
SmallList[T, N].AsMutSlice(mut self): mut []T from self
SmallList[T, N].Iter(&self): SmallListIter[T] from self
SmallList[T, N].IterMut(mut self): SliceIterMut[T] from self
SmallList[T, N].Clear(mut self)
HeapSmallList[T, N].New(a: &Alloc): HeapSmallList[T, N]
HeapSmallList[T, N].Push(mut self, a: &Alloc, x: T into self): OutOfMemory!void
HeapSmallList[T, N].Pop(mut self): ?T
HeapSmallList[T, N].Get(&self, i: int): ?&T
HeapSmallList[T, N].GetMut(mut self, i: int): ?mut T
HeapSmallList[T, N].Set(mut self, i: int, x: T into self)
HeapSmallList[T, N].Replace(mut self, i: int, x: T into self): T
HeapSmallList[T, N].Insert(mut self, a: &Alloc, i: int, x: T into self): OutOfMemory!void
HeapSmallList[T, N].Remove(mut self, i: int): T
HeapSmallList[T, N].Extend(mut self, a: &Alloc, xs: []T): OutOfMemory!void *xs into self
HeapSmallList[T, N].Len(&self): int
HeapSmallList[T, N].Cap(&self): int
HeapSmallList[T, N].IsSpilled(&self): bool
HeapSmallList[T, N].AsSlice(&self): []T from self
HeapSmallList[T, N].AsMutSlice(mut self): mut []T from self
HeapSmallList[T, N].Iter(&self): SmallListIter[T] from self
HeapSmallList[T, N].IterMut(mut self): SliceIterMut[T] from self
HeapSmallList[T, N].Clear(mut self)
HeapSmallList[T, N].Free(self, a: &Alloc)
HeapSmallList[T, N].FreeEmpty(self, a: &Alloc)
HeapSmallList[T, N].FreeEach(self, a: &Alloc, const release: fn(T))
SmallListIter[T].Next(mut self): ?&T from self.xs
Deque[T].Push(mut self, x: T into self): OutOfMemory!void
Deque[T].PopFront(mut self): ?T
Deque[T].GetMut(mut self, i: int): ?mut T
Deque[T].Len(&self): int
Deque[T].Iter(&self): DequeIter[T] from self
Deque[T].IterMut(mut self): DequeIterMut[T] from self
Deque[T].AsSlices(&self): (front: []T, back: []T) from self
Deque[T].Clear(mut self)
Deque[T].WithCapacity(a: &Arena, n: int): OutOfMemory!Deque[T]
Deque[T].Cap(&self): int
Deque[T].Reserve(mut self, n: int): OutOfMemory!void
Deque[T].ShrinkToFit(mut self)
HeapDeque[T].Push(mut self, a: &Alloc, x: T into self): OutOfMemory!void
HeapDeque[T].PopFront(mut self): ?T
HeapDeque[T].GetMut(mut self, i: int): ?mut T
HeapDeque[T].Len(&self): int
HeapDeque[T].Iter(&self): DequeIter[T] from self
HeapDeque[T].IterMut(mut self): DequeIterMut[T] from self
HeapDeque[T].AsSlices(&self): (front: []T, back: []T) from self
HeapDeque[T].Clear(mut self)
HeapDeque[T].WithCapacity(a: &Alloc, n: int): OutOfMemory!HeapDeque[T]
HeapDeque[T].Cap(&self): int
HeapDeque[T].Reserve(mut self, a: &Alloc, n: int): OutOfMemory!void
HeapDeque[T].ShrinkToFit(mut self, a: &Alloc)
HeapDeque[T].Free(self, a: &Alloc)
DequeIter[T].Next(mut self): ?&T from self.ring
DequeIterMut[T].Next(mut self): ?mut T from self.ptr
FixedRing[T, N].New(slots: [N]T): FixedRing[T, N]
FixedRing[T, N].Len(&self): int
FixedRing[T, N].Overwrite(mut self, x: T into self): ?T
FixedRing[T, N].PopFront(mut self): ?T
FixedRing[T, N].Clear(mut self)
PriorityQueue[T].New(a: &Arena): PriorityQueue[T]
PriorityQueue[T].Push(mut self, x: T into self): OutOfMemory!void
PriorityQueue[T].Pop(mut self): ?T
PriorityQueue[T].Peek(&self): ?&T
PriorityQueue[T].Len(&self): int
PriorityQueue[T].Sweep(mut self, const keep: fn(&T): bool): int
PriorityQueue[T].Clear(mut self)
HeapPriorityQueue[T].New(a: &Alloc): HeapPriorityQueue[T]
HeapPriorityQueue[T].Push(mut self, a: &Alloc, x: T into self): OutOfMemory!void
HeapPriorityQueue[T].Pop(mut self): ?T
HeapPriorityQueue[T].Peek(&self): ?&T
HeapPriorityQueue[T].Len(&self): int
HeapPriorityQueue[T].SweepWith(mut self, const keep: fn(&T): bool, const release: fn(T)): int
HeapPriorityQueue[T].Clear(mut self)
HeapPriorityQueue[T].Free(self, a: &Alloc)
HeapPriorityQueue[T].FreeEmpty(self, a: &Alloc)
HeapPriorityQueue[T].FreeEach(self, a: &Alloc, const release: fn(T))
BTree[K, V].New(a: &Arena): BTree[K, V]
BTree[K, V].Set(mut self, k: K into self, v: V into self): OutOfMemory!void
BTree[K, V].Len(&self): int
BTree[K, V].First(&self): ?(key: &K, value: &V) from self
BTree[K, V].Last(&self): ?(key: &K, value: &V) from self
BTree[K, V].IterMut(mut self): BTreeIterMut[K, V] from self
BTree[K, V].RangeMut(mut self, lo: &K, hi: &K): BTreeIterMut[K, V] from self
BTree[K, V].RangeInclusiveMut(mut self, lo: &K, hi: &K): BTreeIterMut[K, V] from self
BTree[K, V].RangeBounds(&self, lo: Bound[K], hi: Bound[K]): BTreeIter[K, V] from self
BTree[K, V].RangeBoundsMut(mut self, lo: Bound[K], hi: Bound[K]): BTreeIterMut[K, V] from self
BTreeIter[K, V].Next(mut self): ?(key: &K, value: &V) from self.tree
BTreeIterMut[K, V].Next(mut self): ?(key: &K, value: mut V) from self.tree
HeapBTree[K, V].New(a: &Alloc): HeapBTree[K, V]
HeapBTree[K, V].GetMut(mut self, k: &K): ?mut V
HeapBTree[K, V].Set(mut self, a: &Alloc, k: K into self, v: V into self): OutOfMemory!void
HeapBTree[K, V].Has(&self, k: &K): bool
HeapBTree[K, V].Len(&self): int
HeapBTree[K, V].Last(&self): ?(key: &K, value: &V) from self
HeapBTree[K, V].IterMut(mut self): BTreeIterMut[K, V] from self
HeapBTree[K, V].Range(&self, lo: &K, hi: &K): BTreeIter[K, V] from self
HeapBTree[K, V].RangeMut(mut self, lo: &K, hi: &K): BTreeIterMut[K, V] from self
HeapBTree[K, V].RangeInclusiveMut(mut self, lo: &K, hi: &K): BTreeIterMut[K, V] from self
HeapBTree[K, V].RangeBounds(&self, lo: Bound[K], hi: Bound[K]): BTreeIter[K, V] from self
HeapBTree[K, V].RangeBoundsMut(mut self, lo: Bound[K], hi: Bound[K]): BTreeIterMut[K, V] from self
HeapBTree[K, V].Free(self, a: &Alloc)
IndexMap[K, V].New(a: &Arena): IndexMap[K, V]
IndexMap[K, V].Get(&self, k: &K): ?&V
IndexMap[K, V].GetMut(mut self, k: &K): ?mut V
IndexMap[K, V].Has(&self, k: &K): bool
IndexMap[K, V].Set(mut self, k: K into self, v: V into self): OutOfMemory!void
IndexMap[K, V].Replace(mut self, k: K into self, v: V into self): OutOfMemory!?V
IndexMap[K, V].Ensure(mut self, k: K into self, v: V into self): OutOfMemory!mut V from self
IndexMap[K, V].Remove(mut self, k: &K): ?V
IndexMap[K, V].Len(&self): int
IndexMap[K, V].Cap(&self): int
IndexMap[K, V].Reserve(mut self, n: int): OutOfMemory!void
IndexMap[K, V].Entry(mut self, k: &K): IndexMapEntry[K, V] from self, k
IndexMapEntry[K, V].Found(&self): bool
IndexMap[K, V].Iter(&self): IndexMapIter[K, V]
IndexMap[K, V].IterMut(mut self): IndexMapIterMut[K, V] from self
IndexMapIter[K, V].Next(mut self): ?(key: &K, value: &V) from self.t
IndexMapIterMut[K, V].Next(mut self): ?(key: &K, value: mut V) from self.slots
HeapIndexMap[K, V].New(a: &Alloc): HeapIndexMap[K, V]
HeapIndexMap[K, V].NewKeyed(a: &Alloc, key: HashKey): HeapIndexMap[K, V]
HeapIndexMap[K, V].Get(&self, k: &K): ?&V
HeapIndexMap[K, V].GetMut(mut self, k: &K): ?mut V
HeapIndexMap[K, V].Has(&self, k: &K): bool
HeapIndexMap[K, V].Set(mut self, a: &Alloc, k: K into self, v: V into self): OutOfMemory!void
HeapIndexMap[K, V].Replace(mut self, a: &Alloc, k: K into self, v: V into self): OutOfMemory!?V
HeapIndexMap[K, V].Ensure(mut self, a: &Alloc, k: K into self, v: V into self): OutOfMemory!mut V from self
HeapIndexMap[K, V].Remove(mut self, k: &K): ?V
HeapIndexMap[K, V].Len(&self): int
HeapIndexMap[K, V].Cap(&self): int
HeapIndexMap[K, V].Reserve(mut self, a: &Alloc, n: int): OutOfMemory!void
HeapIndexMap[K, V].Entry(mut self, k: &K): HeapIndexMapEntry[K, V] from self, k
HeapIndexMapEntry[K, V].Found(&self): bool
HeapIndexMapEntry[K, V].Value(mut self): ?mut V from self
HeapIndexMapEntry[K, V].Insert(mut self, a: &Alloc, k: K into self, v: V into self): OutOfMemory!mut V from self
HeapIndexMap[K, V].Iter(&self): IndexMapIter[K, V]
HeapIndexMap[K, V].IterMut(mut self): IndexMapIterMut[K, V] from self
HeapIndexMap[K, V].Free(self, a: &Alloc)
HeapIndexMap[K, V].FreeEmpty(self, a: &Alloc)
HeapIndexMap[K, V].FreeEach(self, a: &Alloc, const release: fn(K, V))
Bitset.New(a: &Arena, bits: int): OutOfMemory!Bitset
Bitset.Set(mut self, i: int)
Bitset.Remove(mut self, i: int)
Bitset.Has(&self, i: int): bool
Bitset.Count(&self): int
Bitset.ClearAll(mut self)
Bitset.Difference(mut self, other: &Bitset)
Bitset.NextSetBit(&self, start: int): ?int
Bitset.IterOnes(&self): BitsetIterOnes from self
HeapBitset.New(a: &Alloc): HeapBitset
HeapBitset.Cap(&self): int
HeapBitset.Reserve(mut self, a: &Alloc, n: int): OutOfMemory!void
HeapBitset.Resize(mut self, a: &Alloc, bits: int): OutOfMemory!void
HeapBitset.Set(mut self, a: &Alloc, i: int): OutOfMemory!void
HeapBitset.Remove(mut self, i: int)
HeapBitset.Has(&self, i: int): bool
HeapBitset.Count(&self): int
HeapBitset.Len(&self): int
HeapBitset.ClearAll(mut self)
HeapBitset.Difference(mut self, other: &HeapBitset)
HeapBitset.NextSetBit(&self, start: int): ?int
HeapBitset.Union(mut self, a: &Alloc, other: &HeapBitset): OutOfMemory!void
HeapBitset.Intersect(mut self, other: &HeapBitset)
HeapBitset.IterOnes(&self): BitsetIterOnes from self
HeapBitset.Free(self, a: &Alloc)
BitsetIterOnes.Next(mut self): ?int
BTreeSet[T].New(a: &Arena): BTreeSet[T]
BTreeSet[T].Add(mut self, x: T into self): OutOfMemory!bool
BTreeSet[T].Has(&self, x: &T): bool
BTreeSet[T].Remove(mut self, x: &T): bool
BTreeSet[T].Take(mut self, x: &T): ?T
BTreeSet[T].Len(&self): int
BTreeSet[T].First(&self): ?&T from self
BTreeSet[T].Last(&self): ?&T from self
BTreeSet[T].Iter(&self): BTreeSetIter[T]
BTreeSet[T].Range(&self, lo: &T, hi: &T): BTreeSetIter[T] from self
BTreeSet[T].IsSubset(&self, other: &BTreeSet[T]): bool
BTreeSet[T].IsDisjoint(&self, other: &BTreeSet[T]): bool
BTreeSet[T].Union(&self, other: &BTreeSet[T]): BTreeSetOpIter[T] from self, other
BTreeSet[T].Intersection(&self, other: &BTreeSet[T]): BTreeSetOpIter[T] from self, other
BTreeSet[T].Difference(&self, other: &BTreeSet[T]): BTreeSetOpIter[T] from self, other
BTreeSet[T].SymmetricDifference(&self, other: &BTreeSet[T]): BTreeSetOpIter[T] from self, other
BTreeSetIter[T].Next(mut self): ?&T from self.tree
BTreeSetOpIter[T].Next(mut self): ?&T from self.a, self.b
HeapSet[T].New(a: &Alloc): HeapSet[T]
HeapSet[T].Add(mut self, a: &Alloc, x: T into self): OutOfMemory!bool
HeapSet[T].Has(&self, x: &T): bool
HeapSet[T].Remove(mut self, x: &T): bool
HeapSet[T].Take(mut self, x: &T): ?T
HeapSet[T].Len(&self): int
HeapSet[T].Iter(&self): HeapSetIter[T]
HeapSet[T].IsSubset(&self, other: &HeapSet[T]): bool
HeapSet[T].IsDisjoint(&self, other: &HeapSet[T]): bool
HeapSet[T].Union(&self, other: &HeapSet[T]): HeapSetOpIter[T] from self, other
HeapSet[T].Intersection(&self, other: &HeapSet[T]): HeapSetOpIter[T] from self, other
HeapSet[T].Difference(&self, other: &HeapSet[T]): HeapSetOpIter[T] from self, other
HeapSet[T].SymmetricDifference(&self, other: &HeapSet[T]): HeapSetOpIter[T] from self, other
HeapSet[T].Free(self, a: &Alloc)
HeapSet[T].FreeEmpty(self, a: &Alloc)
HeapSet[T].FreeEach(self, a: &Alloc, const release: fn(T))
HeapSetIter[T].Next(mut self): ?&T from self.t
HeapSetOpIter[T].Next(mut self): ?&T from self.a, self.b

// std.binary
struct Order {
Order.U16(self, src: []u8, at: int): Bounds!u16
Order.PutI16(self, dst: mut []u8, at: int, x: i16): Bounds!void

// std.testing
testing.CheckAllocations(inner: &Alloc, first: int, end: int, persistent: bool, const exercise: fn(f: &mem.Failing, at: int)): testing.AllocationLimit|testing.AllocationLeak!(points: int, peak: int)
```
