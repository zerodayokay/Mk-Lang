# std.coll

`std.coll` adds nine container families to the prelude's `List`, `Map` and `Set`.

- `SmallList` and `HeapSmallList`, lists with inline storage for up to `N` elements before spilling.
- `Deque` and `HeapDeque`, double-ended queues.
- `FixedRing`, an inline queue with a hard limit.
- `PriorityQueue` and `HeapPriorityQueue`, which always give their least element.
- `BTree` and `HeapBTree`, maps that keep their keys in order.
- `IndexMap` and `HeapIndexMap`, hash maps that iterate in insertion order.
- `BTreeSet`, a set that keeps its members in order, with union, intersection and difference.
- `HeapSet`, the heap form of the prelude's hash `Set`, with the same set operations.
- `Bitset` and `HeapBitset`, fixed and dynamically growing sets of small integers.

Reach for it when a `List`, a `Map` or a `Set` does the job badly. That is when small lists should stay inline without allocating, when you push at the front, want "the next smallest", iterate in sorted order or over a range of keys, iterate in the order keys went in, combine sets, keep a set that outlives any arena, or keep one bit per flag.

Read the [library guide](README.md) first.

```mk
// verdict: parse
import std.coll
```

## Contents

- [The main pieces](#the-main-pieces)
- [Arena and heap forms](#arena-and-heap-forms)
- [Bounded input and history](#bounded-input-and-history)
- [Order](#order)
- [Bitsets and borrowed words](#bitsets-and-borrowed-words)
- [Freeing a heap container](#freeing-a-heap-container)
- [Linear elements](#linear-elements)
- [Memory and cost](#memory-and-cost)
- [Examples](#examples): [a queue with two ends](#a-queue-with-two-ends), [the next job by due date](#the-next-job-by-due-date), [sorted keys and ranges](#sorted-keys-and-ranges), [keys in insertion order](#keys-in-insertion-order), [counting scratch keys](#counting-scratch-keys-in-input-order), [a sieve in a bitset](#a-sieve-in-a-bitset), [a heap tree that owns its values](#a-heap-tree-that-owns-its-values), [inline lists that spill only when needed](#inline-lists-that-spill-only-when-needed), [a heap priority queue and growing bitsets](#a-heap-priority-queue-and-growing-bitsets), [sets in order and set operations](#sets-in-order-and-set-operations), [a hash set on the heap](#a-hash-set-on-the-heap)
- [API](#api)

## The main pieces

| Task | Use |
|---|---|
| Store up to `N` elements inline, spill only on growth | `SmallList[T, N]`: `Push`, `Pop`, `Get`, `GetMut`, `Set`, `Insert`, `Remove`, `Extend`, `AsSlice`, `AsMutSlice`, `Iter`, `IterMut`, `Clear`, `IsSpilled` |
| Push and pop at both ends, index or iterate from the front | `Deque`: `Push`, `Pop`, `PushFront`, `PopFront`, `Get`, `GetMut`, `Iter`, `IterMut`, `AsSlices`, `Clear`; `WithCapacity`, `Cap`, `Reserve`, `ShrinkToFit` |
| Limit a queue or history to N plain values | `FixedRing[T, N]` with `TryPush`, `Overwrite`, `PopFront`, `Get`, `AsSlices` and `Clear` |
| Take the least element first | `PriorityQueue` has `Push`, `Pop`, `Peek`, `Sweep` and `Clear`. Use `SweepWith` on a `HeapPriorityQueue` |
| A map in key order, with ranges | `BTree` and `HeapBTree` have `Set`, `Replace`, `Ensure`, `Get`, `GetMut`, `Has`, `Remove`, `First`, `Last`, `Iter`, `Range`, `RangeInclusive`, `RangeBounds` and the mutable walks |
| A hash map in insertion order | `IndexMap` with `NewKeyed`, `Cap`, `Reserve`, `Entry`, `Set`, `Replace`, `Ensure`, `Get`, `GetMut`, `Has`, `Remove`, `Iter`, `IterMut` |
| A set in order, with ranges and set operations | `BTreeSet`: `Add`, `Has`, `Remove`, `Take`, `First`, `Last`, `Iter`, `Range`, `IsSubset`, `IsDisjoint`, `Union`, `Intersection`, `Difference`, `SymmetricDifference` |
| A hash set whose members may own memory or be linear | `HeapSet`: `Add`, `Has`, `Remove`, `Take`, `Iter`, and the set operations of `BTreeSet` |
| One bit per small integer | `Bitset` provides `Set`, `Remove`, `Has`, `Count`, `ClearAll`, `Difference`, `NextSetBit` and `IterOnes`. `HeapBitset` adds `Cap`, `Reserve`, `Resize`, `Union` and `Intersect` |
| Search an existing array of words | `coll.NextSetBit(words, bits, start)` |
| The same, outliving any arena | `HeapSmallList`, `HeapDeque`, `HeapPriorityQueue`, `HeapBTree`, `HeapIndexMap`, `HeapBitset` |
| Give a heap container back | `Free`, `FreeEmpty`, `FreeEach` |

Every container has `New` and `Len`. `SmallList`, `Deque`, `PriorityQueue`, `BTree`, `IndexMap`, `BTreeSet` and `Bitset` take an `&Arena`; `HeapSmallList`, `HeapDeque`, `HeapPriorityQueue`, `HeapBTree`, `HeapIndexMap`, `HeapSet` and `HeapBitset` take an `&Alloc`.

## Arena and heap forms

`SmallList`, `Deque`, `PriorityQueue`, `BTree`, `IndexMap`, `BTreeSet` and `Bitset` live in an arena, as `List` does. They need no release: the arena frees them with everything else it holds. Each is a view that borrows its arena, so the arena is not reset or freed while the container is in use.

`HeapSmallList`, `HeapDeque`, `HeapPriorityQueue`, `HeapBTree`, `HeapIndexMap` and `HeapBitset` are the heap forms, as `HeapList` is the heap form of `List`. They follow the library's [heap-container rules](README.md#3-memory-allocators-and-arenas). A call that grows the container or gives its storage back panics (`wrong allocator`, code 12) when the `a` it is given is not the allocator given to `New`. A call with room may skip that check. Outgrown buffers on `HeapSmallList`, `HeapDeque`, `HeapPriorityQueue`, `HeapIndexMap` and `HeapBitset` are freed immediately on growth. All heap forms are `Send` and `Share` when their elements are.

`HeapSet` is the heap form of the prelude's arena `Set`. It checks its allocator on every `Add`, not only on growth, and frees its old arrays when it grows.

`SmallList`, `HeapSmallList`, `Deque`, `HeapDeque`, `BTree`, `HeapBTree`, `IndexMap` and `HeapIndexMap` provide `GetMut` and `IterMut` to borrow elements mutably while iterating or indexing. Both `GetMut` and `Get` return `none` for an out-of-range index or missing key.

## Bounded input and history

Use `FixedRing[T, N]` for a queue whose capacity is known at compile time. It holds an array and two indices inline. `New` takes a copy of an initialized `[N]T` and starts empty. This works for a type like `str`, which has no all-zero value. For a zero-valid type such as `u8`, `var q: coll.FixedRing[u8, 512] = Zero()` also starts empty.

| Operation | Space left | Full, N > 0 | N = 0 |
|---|---|---|---|
| `TryPush(x)` | Appends x and returns `none` | Returns `some(x)` unchanged and keeps the queue intact | Returns `some(x)` |
| `Overwrite(x)` | Appends x and returns `none` | Returns the oldest value in `some` and appends x in its place at the back | Returns `some(x)` |

`PopFront()` removes and returns the oldest value, or `none` when empty. `Get(i)` borrows the i-th oldest, or returns `none` outside `0..Len()`. Walk `AsSlices().front` then `.back` for FIFO order. Only a wrapped ring has a second nonempty slice.

```mk
// verdict: ok
import std.coll

export Main(sys: &System): WriteError!void {
    var q := coll.FixedRing[str, 2].New([""; 2])
    Assert(q.TryPush("a").IsNone())
    Assert(q.TryPush("b").IsNone())
    Assert(q.TryPush("c").Must() == "c")
    Assert(q.Overwrite("c").Must() == "a")
    parts := q.AsSlices()
    for run in [parts.front, parts.back] {
        for word in run {
            try sys.Print("{word}\n", (word))
        }
    }
    Assert(q.PopFront().Must() == "b")
    q.Clear()
    Assert(q.Len() == 0)
}
```

The example prints `b` and `c` on separate lines. Finish using borrowed values and both slices before any mutation.

```mk
// verdict: reject E0501
import std.coll

Oldest(q: mut coll.FixedRing[int, 2]): int {
    oldest := q.Get(0) else return -1
    _ = q.Overwrite(9) // <- E0501
    return *oldest
}
```

```mk
// verdict: reject E0501
import std.coll

Wrapped(q: mut coll.FixedRing[int, 2]): int {
    parts := q.AsSlices()
    q.Clear() // <- E0501
    return parts.back.Len()
}
```

The ring and its elements are `Plain`. A snapshot copies every slot, including inactive ones. `PopFront` and `Clear` change only indices. They leave the bytes in place and do not end loans stored in the ring. Both insertion signatures use `into self`, even when an input is returned. Keep borrowed data alive for as long as the ring or a copy can use it.

```mk
// verdict: reject E0505
import std.coll

Keep() {
    var q := coll.FixedRing[str, 2].New([""; 2])
    {
        data: [1]u8 = [65]
        _ = q.TryPush(str.From(data[..]).Must()) // <- E0505
        q.Clear()
    }
    Assert(q.Len() == 0)
}
```

Use `HeapDeque` for linear elements and release them with [the appropriate free operation](#freeing-a-heap-container).

```mk
// verdict: reject E0701
import std.coll
import std.fs

Files(q: &coll.FixedRing[fs.File, 8]) { // <- E0701
    _ = q
}
```

Ordinary array size limits apply. Negative capacities fail at compile time. Each zero-sized element still takes one logical slot. Index arithmetic wraps at N without adding two potentially large indices. Construction and queue operations can run at compile time and on a freestanding target. The fields determine `Send` and `Share` as for `[N]T`. Synchronize shared mutation in the caller.

Use `Deque.WithCapacity` for a run-time limit and check `Len()` against that limit before a push. `Cap()` can be larger. The [storage comparison](../design/fixed-ring.md) shows why chat and kernel input use inline slots.

## Order

- `SmallList[T, N]` and `HeapSmallList[T, N]` keep elements in index order (`0..Len()`), implement `Slice[T]`, store up to `N` elements directly inside the container value with no allocation (`IsSpilled() == false`), and spill to the arena or allocator once `Len()` passes `N`.
- `PriorityQueue[T]` and `HeapPriorityQueue[T]` need `T: Ord`. `Pop` and `Peek` give the least element by `Ord.Less`. Equal elements come out in no stated order.
- `BTree[K, V]` and `HeapBTree[K, V]` need `K: Ord` and iterate in ascending key order. `First()` and `Last()` borrow the least and greatest entries as `?(key: &K, value: &V)`, returning `none` for an empty tree. See [sorted keys and ranges](#sorted-keys-and-ranges) for the choice of endpoints.
- `IndexMap[K, V]` and `HeapIndexMap[K, V]` need `K: Hash + Eq` and iterate in insertion order, as a JavaScript `Map` does. New keys go last. Updating an existing key through `Set`, `Replace`, `Ensure` or `Entry` keeps its position. Removing and reinserting it puts it last. `New` uses the fixed hash of the prelude's `Map.New`. For untrusted input pass a fresh `HashKey.New(io)` to `NewKeyed`. The seed affects lookup, and iteration always follows insertion order. At compile time use `New` or a deterministic `HashKey.Of(k0, k1)`. Keys that compare equal must hash equally. Keep their hash and equality stable while borrowed or stored.
- `BTreeSet[T]` needs `T: Ord` and iterates in ascending order; `First` and `Last` are the least and greatest member, and `Range(lo, hi)` runs as `BTree`'s does. `Union`, `Intersection`, `Difference` and `SymmetricDifference` are lazy iterators over both sets that yield the result in ascending order, each member once, and allocate nothing.
- `HeapSet[T]` needs `T: Hash + Eq`, and its order is unspecified, as `Map`'s is. Its `Union` and `SymmetricDifference` yield the members from `self` first, then those from `other`; `Intersection` and `Difference` walk `self` only.
- In a `Deque` or `HeapDeque`, `Get(0)` is the front and `Get(Len() - 1)` the back; `PushFront` adds before `Get(0)`. `Iter` and `IterMut` walk elements from front to back, and `AsSlices` exposes the ring's one or two contiguous segments.
- Both bitsets visit set bits in ascending index order.

## Bitsets and borrowed words

`Len()` counts bit positions, including clear bits. `Count()` counts set bits. Each live word holds 64 bits, lowest index first. Unused bits of the last live word stay clear. `Difference(&other)` clears every bit that is also set in `other`. It changes only the receiver and keeps its length and capacity, even if the lengths differ. Positions past the end of the shorter set count as clear.

- `Bitset.New(arena, bits)` fixes the length and clears every bit. `Has`, `Set` and `Remove` panic outside `0..Len()`. This arena view is neither `Send` nor `Share`.
- `HeapBitset.New(a)` starts empty. `Set(a, i)` extends the length through `i` when needed. Beyond the end, `Has` returns false and `Remove` does nothing. `Union` grows to the longer length and `Intersect` keeps the receiver's length. `Resize` clears truncated bits and newly visible positions. The heap form is linear, `Send` and `Share`. End it with `Free(a)`.
- `HeapBitset.Reserve(a, n)` reserves **additional bits**, leaving the length and contents alone. After success, `Cap() >= Len() + n`. `Cap()` counts bits in whole words up to the largest `int`. A `Set`, `Resize` or `Union` that fits needs no allocator request. Shrinking the length and `ClearAll` keep the buffer. If growth fails or a requested length overflows, the call returns `OutOfMemory` with the original set and capacity intact. Negative indices, lengths and reservation counts panic (`bounds`, code 2).

Use `IterOnes()` for a complete walk. The iterator borrows the set through its last use, so mutation and release must wait. To change membership between searches, use `NextSetBit(start)`. It returns a copied index at or after `start`, or `none` if the rest is clear or `start >= Len()`. The next call sees any changes. A packed bit has no separate address to lend as a `mut bool`.

```mk
// verdict: ok
import std.coll

// Remove the blocked jobs, then take each remaining job in turn.
export Main(sys: &System): OutOfMemory!void {
    var ready := try coll.Bitset.New(sys.arena, 130)
    var blocked := try coll.Bitset.New(sys.arena, 65)
    for slot in [1, 64, 129] {
        ready.Set(slot)
    }
    blocked.Set(64)
    ready.Difference(&blocked)
    Assert(ready.Count() == 2)
    var start := 0
    for slot := ready.NextSetBit(start) {
        Assert(slot == 1 || slot == 129)
        ready.Remove(slot)
        start = slot + 1
    }
    Assert(start == 130 && ready.Count() == 0)
}
```

```mk
// verdict: reject E0501
import std.coll

Grow(a: &Alloc, bits: mut coll.HeapBitset): OutOfMemory!void {
    var it := bits.IterOnes()
    try bits.Reserve(a, 64) // <- E0501
    _ = it.Next()
}
```

For inline storage, `coll.NextSetBit(words, bits, start)` searches just the first `bits` positions of a borrowed `[]u64`. Bit zero is the low bit of the first word. Padding and extra words may contain anything. A negative start or length, or a length that needs more words than the slice holds, panics (code 2). The [chat server](../../Dogfoods/chat/README.md#design) uses this function to walk a room without allocating or copying its member table. All three searches skip zero words. They also work at compile time, where [`EvalArena()`](../reference.md#compile-time-arenas-and-static-slices) can supply bitset storage.

## Freeing a heap container

| Call | Use it when | What it does |
|---|---|---|
| `Free(a)` | The elements are not linear, or are `Free` | Frees every element with its own `Free`, then the storage. It never panics, except for the wrong allocator |
| `FreeEach(a, release)` | The elements are linear and not `Free`, such as files | Hands every element to `release`, a function literal that may capture locals, then frees the storage |
| `FreeEmpty(a)` | The container is already empty | Frees the storage; panics (`free non-empty`, code 11) if an element is left |

`HeapBitset` holds only bits and ends with `Free(a)`. Calls that overwrite an entry of a `HeapBTree` or a `HeapIndexMap` free what they displace with the `a` they take, as `HeapMap` does:

- A `Set` that finds its key frees the old value, and the key it was given.
- An `Ensure` that finds its key keeps the stored entry and frees both arguments. `HeapBTree.Ensure` checks the allocator on every call, including a hit.
- A `Replace` frees the key it was given, and returns the old value.

`HeapSet.Add` of a member already present frees the member it was given and keeps the stored one.

## Linear elements

No call drops a linear value without saying so. Where a call would drop a key or a value and cannot free it, or would store it where its arena frees it, the element type must not be linear. A call that breaks this is E0701 at the call:

- `HeapSmallList.Free`, `HeapDeque.Free`, `HeapPriorityQueue.Free` and `HeapBTree.Free` need elements that are not linear or are `Free`. The diagnostic names `FreeEach` and `FreeEmpty`.
- `HeapSmallList.Set` needs non-linear or `Free` values. `HeapSmallList.Extend` needs non-linear elements. `HeapSmallList.Clear` and `HeapPriorityQueue.Clear` panic with code 11 if called while linear elements remain.
- `HeapBTree.Set` and `HeapBTree.Ensure` require each linear key or value to implement `Free`. `HeapBTree.Replace` hands back the old value, so this requirement applies only to its key. If the diagnostic names `K`, choose a non-linear key or implement `Free` for the key type. All three methods release the incoming key when it matches a stored one.
- An arena container frees what it holds with its arena, unconsumed, so it holds no linear value. `SmallList`'s `Push`/`Insert`/`Set`/`Extend`, `Deque`'s `Push`/`PushFront`, `PriorityQueue.Push` and the arena `BTree`'s `Set`, `Replace` and `Ensure` refuse a linear element, key or value. The diagnostic names `HeapSmallList`, `HeapDeque`, `HeapPriorityQueue` or `HeapBTree`, which hold one.
- `Remove` by key, on either tree, drops the stored key, so `K` may not be linear.
- `IndexMapEntry.Insert` rejects a linear key or value with E0701. `HeapIndexMapEntry.Insert` can move both into an empty entry, including linear resources without `Free`. Use `FreeEach` to consume them, or `FreeEmpty` after removing every value with a non-linear key.
- The arena `IndexMap`'s `Set`, `Replace` and `Ensure` panic (code 8) for a linear key or value, and so does `HeapIndexMap.Remove` for a linear key. A `HeapIndexMap` call that releases a linear value that is not `Free` panics (`free non-empty`, code 11); give such a map back with `FreeEach`.
- The sets hold to the same rules. `BTreeSet.Add` refuses a linear member, since the arena would free it; the diagnostic names `HeapSet`. `BTreeSet.Remove` and `HeapSet.Remove` drop the stored member, so `T` may not be linear: `Take` hands it back instead. `HeapSet.Add` (which frees the given member when it finds one present) and `HeapSet.Free` need members that are not linear or are `Free`, as does a container that holds a `HeapSet`.

```mk
// verdict: reject E0701
// Free cannot close files, so a deque of them is given back with FreeEach
import std.coll
import std.fs

Leak(a: &Alloc, files: coll.HeapDeque[fs.File]) {
    files.Free(a) // <- E0701
}
```

```mk
// verdict: ok
import std.coll
import std.fs

CloseAll(a: &Alloc, files: coll.HeapDeque[fs.File]) {
    files.FreeEach(a, fn(f: fs.File) { f.Abandon() })
}
```

The following key owns a label but compares by ID. On the second write, the tree keeps the first label, frees the incoming key and updates the value. If insertion fails, the caller still owns the incoming key.

```mk
// verdict: ok
import std.coll

linear struct Key {
    id: int
    label: HeapText
}

impl Ord for Key {
    Less(&self, other: &Key): bool {
        return self.id < other.id
    }
}

impl Free for Key {
    Free(self, a: &Alloc) {
        Key(label, ..) := self
        label.Free(a)
    }
}

export Main(sys: &System): OutOfMemory!void {
    a := sys.heap.Alloc()
    var counts := coll.HeapBTree[Key, int].New(a)
    defer counts.Free(a)
    for name in ["first", "second"] {
        var label := HeapText.New(a)
        label.Set(a, name) else {
            label.Free(a)
            fail OutOfMemory
        }
        key := Key(id: 7, label)
        counts.Set(a, key, name.Len()) else {
            key.Free(a)
            fail OutOfMemory
        }
    }
    Assert(counts.Len() == 1)
    Assert(*counts.First().Must().value == 6)
    Assert(counts.First().Must().key.label.Str() == "first")
}
```

The [memory guide](../memory.md#r2-linear-values-are-consumed-exactly-once-on-every-path) has the rule for linear values.

## Memory and cost

| Operation | Cost | Allocation |
|---|---|---|
| `SmallList` and `HeapSmallList`: `Push`, `Pop`, `Get`, `GetMut` | O(1); `Push` amortized once spilled | None while `Len() <= N`; then growth allocates and `HeapSmallList` frees outgrown heap arrays immediately |
| `Deque` and `HeapDeque`: push, pop, `Get`, `GetMut` | O(1); a push amortized | A full deque doubles its buffer (`HeapDeque` frees the old buffer immediately) |
| `FixedRing[T, N]` | O(N) to construct or copy, worst-case O(1) for each other operation with fixed-size T, O(Len()) to walk both slices | None. Storage is `[N]T`, two `int` indices and any alignment padding |
| `Deque` and `HeapDeque`: `WithCapacity`, `Cap`, `Reserve`, `ShrinkToFit` | `Cap` O(1); `Reserve` O(1) with room, else a copy of at most `Len()` values; `ShrinkToFit` O(`Len()`) | `WithCapacity(a, n)` sizes the ring to the smallest power of two that holds `n`, and `Reserve(n)` (`HeapDeque.Reserve(a, n)`) to the smallest that holds `Len() + n` when the room is missing, so that many pushes take no growth; `ShrinkToFit` (`HeapDeque.ShrinkToFit(a)`) shrinks it to the smallest power of two that holds the values, a `Deque` only when its buffer is the arena's last block. A negative count panics (code 2), and `OutOfMemory` leaves the deque unchanged |
| `PriorityQueue` and `HeapPriorityQueue`: `Push`, `Pop` | O(log n) compares | `Push`: a full queue grows its array (`HeapPriorityQueue` frees old arrays immediately); `Pop`: none |
| `PriorityQueue.Peek` / `HeapPriorityQueue.Peek` | O(1) | None |
| `PriorityQueue.Sweep` / `HeapPriorityQueue.SweepWith` | One predicate call per entry, O(n) comparisons and moves | Keeps the buffer. Only callbacks can allocate |
| `Get`, `GetMut`, `First`, `Last`, `Remove` on either tree map | O(log n) | None |
| `Set`, `Replace`, `Ensure` on either tree map | O(log n) | On insertion, up to one sibling per split level and a new root |
| `Iter`, `Range`, `RangeInclusive`, `RangeBounds` and their mutable forms on either tree map | O(log n) to start, O(log n + k) to visit k entries | None |
| `IndexMap` and `HeapIndexMap`: `Get`, `GetMut`, `Has`, `Set`, `Replace`, `Ensure`, `Remove` | Expected O(1); an insert amortized | A full entry array is packed in place when half of it is removed, else doubled with its index (`HeapIndexMap` frees the old arrays immediately); `Remove`: none |
| Ordered maps with `Entry`, `Found`, `Value`, `Insert` | One lookup in `Entry`, O(1) for `Found` and `Value`, one equality check in `Insert` plus the cost of appending | Only `Insert` can allocate, as for `Set` |
| Ordered maps with `Cap`, `Reserve` | O(1) except when `Reserve` has to pack or grow | Only growth allocates |
| `Iter`, `IterMut` (`IndexMap` / `HeapIndexMap`) | O(1) a step, plus the removed entries skipped since the array was last packed | None |
| `BTreeSet`: `Add`, `Has`, `Remove`, `Take`, `First`, `Last` | O(log n) | At most one node per level, on `Add` |
| `HeapSet`: `Add`, `Has`, `Remove`, `Take` | Expected O(1) | A full table doubles its arrays on `Add` and frees the old ones |
| Set operations: `Union`, `Intersection`, `Difference`, `SymmetricDifference`, `IsSubset`, `IsDisjoint` | `BTreeSet`: O(n + m) compares for a whole walk; `HeapSet`: expected O(1) a member, plus a walk over the tables | None |
| Bitset `Set`, `Remove`, `Has` | O(1) in range. `HeapBitset.Set` is amortized O(1) for successive indices. A jump clears new words and may copy the live words | Only `HeapBitset.Set` past capacity can grow the buffer |
| `HeapBitset.Cap` and `Reserve` | O(1) with room. Growth may copy all live words | Growth takes the largest of four words, twice the old capacity and the required word count. It resizes in place or frees the old buffer after copying |
| Bitset `Count`, `ClearAll`, `Difference`, `Intersect`, `Union` and `Resize` | Linear in live words. `Difference` visits the shorter set. `Union` and `Resize` take at most linear work in the larger length in words | Only `Union` and `Resize` can grow the buffer |
| Bitset `NextSetBit` and `IterOnes` | O(1 + words skipped) per search or step. O(words + set bits) for a complete walk | None |

`New` allocates nothing for any container but `Bitset`, which allocates its words at once. A growing arena container leaves its old buffer to the arena, as `List` does; heap containers free outgrown backing arrays immediately. A node that `Remove` empties is kept and reused by a later `Set`, so a tree that keeps changing does not grow its arena without bound.

A push or `Set` grows the container before it takes the element, so one that fails with `OutOfMemory` leaves the element with you and changes nothing.

**Ordered hash maps.** `Cap()` counts positions, including holes left by removals. To insert `n` new keys without another allocation, call `Reserve(n)` on an arena map or `Reserve(a, n)` on a heap map. A reservation packs holes in place when that suffices. Otherwise it grows directly to a power of two of at least four positions. Zero reserves nothing, negative `n` panics (code 2), and a request above the limit of 2³⁰ total entries fails with `OutOfMemory`. On failure the contents, order and capacity stay unchanged. A heap map frees partial arrays immediately. An arena may retain them until reset or release. Empty maps allocate nothing. Even a zero-sized key and value need the hash and position arrays on the first insert.

For fixed-size keys and well-distributed hashes, a lookup takes expected O(1) and a new insertion takes expected amortized O(1). Include the cost of hashing the key and comparing matching candidates, which can each scan the full key for text. A probe can visit O(capacity) slots, including removed entries. Packing or growing rebuilds the index from stored hashes without calling `Hash` or `Eq`. It costs expected O(capacity), or O(capacity + Len()²) if all hashes collide. Iteration visits live entries in order, skipping holes. `IterMut` lends each value once and leaves the keys read-only.

## Examples

Each program below runs as written with `mk run`.

### A queue with two ends

```mk
// verdict: ok
import std.coll

export Main(sys: &System): OutOfMemory|WriteError!void {
    var q := coll.Deque[int].New(sys.arena)
    try q.Push(2) // back
    try q.Push(3)
    try q.PushFront(1) // front
    try sys.Print("len {n}, first {f}\n", (n: q.Len(), f: *q.Get(0).Must()))
    if x := q.GetMut(2) {
        *x = 30 // change the back value in place
    }
    for x := q.PopFront() {
        try sys.Print("{x}\n", (x))
    }
}
```

```text
$ mk run deque.mk
len 3, first 1
1
2
30
```

- `Push` and `Pop` work at the back, as on `List`; `PushFront` and `PopFront` at the front.
- `for x := q.PopFront()` runs until `PopFront` returns `none`.

### The next job by due date

```mk
// verdict: ok
import std.coll

struct Job {
    due: int
    name: str
}

impl Eq for Job {
    Eq(&self, other: &Job): bool {
        return self.due == other.due
    }
}

impl Ord for Job {
    Less(&self, other: &Job): bool {
        return self.due < other.due // the earliest due date comes out first
    }
}

export Main(sys: &System): OutOfMemory|WriteError!void {
    var q := coll.PriorityQueue[Job].New(sys.arena)
    try q.Push(Job(due: 30, name: "deploy"))
    try q.Push(Job(due: 10, name: "build"))
    try q.Push(Job(due: 20, name: "test"))
    if next := q.Peek() {
        try sys.Print("next: {name}\n", (name: next.name))
    }
    for job := q.Pop() {
        try sys.Print("{due} {name}\n", (due: job.due, name: job.name))
    }
}
```

```text
$ mk run jobs.mk
next: build
10 build
20 test
30 deploy
```

- The queue's order is the element's `Ord`. For the largest first, reverse the comparison in `Less`.
- `Peek` leaves the element in place; `Pop` removes it.

### Removing cancelled jobs

Use `Sweep` to discard a batch of cancelled jobs. It calls `keep` once for each entry in heap array order and returns the number removed. The predicate borrows one entry for the call and may capture a cancellation table. The queue rebuilds in place, with no order promised among equal priorities. Include an arrival number in the comparison if ties matter. The [orderbook replay](../design/priority-and-recency.md) illustrates when to sweep.

```mk
// verdict: ok
import std.coll

export Main(sys: &System): OutOfMemory!void {
    var q := coll.PriorityQueue[int].New(sys.arena)
    for due in [8, 2, 7, 5] {
        try q.Push(due)
    }
    cutoff := 5
    removed := q.Sweep(fn(due: &int): bool { return *due >= cutoff })
    Assert(removed == 1 && q.Len() == 3 && q.Pop().Must() == 5)
}
```

A heap queue hands each rejected value to `release` immediately. That callback consumes the value and can close a resource or pass it to another owner. The queue still owns every survivor.

```mk
// verdict: ok
import std.coll

linear struct Job {
    due: int
    name: HeapText
}

impl Ord for Job {
    Less(&self, other: &Job): bool {
        return self.due < other.due
    }
}

Cancel(a: &Alloc, jobs: mut coll.HeapPriorityQueue[Job], cutoff: int): int {
    return jobs.SweepWith(
        fn(job: &Job): bool { return job.due >= cutoff },
        fn(job: Job) {
            Job(name, ..) := job
            name.Free(a)
        },
    )
}
```

Empty queues invoke neither callback. Both operations work with zero-sized elements and use the same exclusive loan as `Pop`. A reference from `Peek` must have its last use before the sweep.

```mk
// verdict: reject E0501
import std.coll

Stale(q: mut coll.PriorityQueue[int]) {
    if first := q.Peek() {
        _ = q.Sweep(fn(x: &int): bool { return *x > 0 }) // <- E0501
        _ = *first
    }
}
```

```mk
// verdict: reject E0501
import std.coll

Stale(q: mut coll.HeapPriorityQueue[int]) {
    if first := q.Peek() {
        _ = q.SweepWith(fn(x: &int): bool { return *x > 0 }, fn(x: int) {}) // <- E0501
        _ = *first
    }
}
```

### Sorted keys and ranges

Both tree maps accept the same bounds. The `Mut` forms share each key and lend its value mutably once. The iterator and the entries it yields borrow the tree. The iterator keeps no reference to the bounds.

| Walk | Keys returned |
|---|---|
| `Range(&lo, &hi)`, `RangeMut(&lo, &hi)` | `lo <= key < hi` |
| `RangeInclusive(&lo, &hi)`, `RangeInclusiveMut(&lo, &hi)` | `lo <= key <= hi`, including a single matching key for equal ends |
| `RangeBounds(lo, hi)`, `RangeBoundsMut(lo, hi)` | Each `coll.Bound[K]` can be `Included(key: &k)`, `Excluded(key: &k)` or `Unbounded` |

An inverted range is empty. Equal ends yield nothing unless both include their key. The tree steps past a matching entry to implement an inclusive upper bound. This works for strings and the largest integer alike.

`Ensure(k, initial)` searches once and returns a mutable borrow of the value. The heap form takes its allocator first. On a hit the tree keeps its stored key and value. On a miss the tree reserves the nodes it needs before moving any entries. If allocation fails, the caller still owns both arguments and the entries stay unchanged. The heap tree releases the new nodes, while the arena tree keeps any spares for a retry.

```mk
// verdict: ok
import std.coll

const MaxTick: i64 = 9223372036854775807

export Main(sys: &System): OutOfMemory!void {
    var counts := coll.BTree[i64, int].New(sys.arena)
    for price in [MaxTick, 5, MaxTick] {
        count := try counts.Ensure(price, 0)
        *count += 1
    }
    Assert(*counts.First().Must().key == 5)
    Assert(*counts.Last().Must().value == 2)
    var top := counts.RangeInclusive(&MaxTick, &MaxTick)
    Assert(*top.Next().Must().key == MaxTick && top.Next().IsNone())
    var cut: i64 = 5
    var higher := counts.RangeBounds(coll.Bound.Excluded(key: &cut), coll.Bound[i64].Unbounded)
    cut = 0
    Assert(*higher.Next().Must().key == MaxTick && higher.Next().IsNone())
}
```

Copy the key before removing an entry if you need it afterward. Reading a borrowed entry after a structural change is an error.

```mk
// verdict: reject E0501
import std.coll

RemoveFirst(t: mut coll.BTree[int, int]) {
    if first := t.First() {
        _ = t.Remove(&0) // <- E0501
        _ = *first.value
    }
}
```

An arena cannot consume a linear value at the end of its lifetime. Use a heap tree for owned values.

```mk
// verdict: reject E0701
import std.coll

Store(t: mut coll.BTree[int, HeapText], text: HeapText) {
    _ = t.Ensure(1, text).Must() // <- E0701
}
```

The half-open walk below lists names starting at `"b"` and stopping before `"n"`.

```mk
// verdict: ok
import std.coll

export Main(sys: &System): OutOfMemory|WriteError!void {
    var scores := coll.BTree[str, int].New(sys.arena)
    for p in [(name: "mia", n: 7), (name: "ben", n: 4), (name: "zoe", n: 9), (name: "ada", n: 5)] {
        try scores.Set(p.name, p.n)
    }
    try scores.Set("ben", 12) // a present key gets the new value
    var all := scores.Iter()
    for e := all.Next() { // in key order
        try sys.Print("{k} = {v}\n", (k: *e.key, v: *e.value))
    }
    var mid := scores.Range(&"b", &"n") // from "b" up to, not including, "n"
    for e := mid.Next() {
        try sys.Print("in b..n: {k}\n", (k: *e.key))
    }
    _ = scores.Remove(&"zoe")
    try sys.Print("{n} left, has zoe: {z}\n", (n: scores.Len(), z: scores.Has(&"zoe")))
}
```

```text
$ mk run scores.mk
ada = 5
ben = 12
mia = 7
zoe = 9
in b..n: ben
in b..n: mia
3 left, has zoe: false
```

- `Next` returns each entry as `(key: &K, value: &V)`, borrowed from the tree.
- `Remove` returns the removed value, or `none` when the key is absent.

### Keys in insertion order

```mk
// verdict: ok
import std.coll

export Main(sys: &System): OutOfMemory|WriteError!void {
    var props := coll.IndexMap[str, int].New(sys.arena)
    for p in [
        (name: "width", n: 640),
        (name: "height", n: 480),
        (name: "depth", n: 24),
        (name: "alpha", n: 1),
    ] {
        try props.Set(p.name, p.n)
    }
    try props.Set("height", 400) // a present key keeps its place
    _ = props.Remove(&"depth")
    try props.Set("depth", 32) // a removed key set again comes last
    var all := props.Iter()
    for e := all.Next() { // in insertion order
        try sys.Print("{k} = {v}\n", (k: *e.key, v: *e.value))
    }
}
```

```text
$ mk run props.mk
width = 640
height = 400
alpha = 1
depth = 32
```

- The order is the order the keys first went in, whatever their hashes, as in a JavaScript object or `Map`.

### Counting scratch keys in input order

An entry borrows the search key and the map. Only a missing key needs a copy in the map's arena. This example resets the input arena after each word.

```mk
// verdict: ok
import std.coll

export Main(sys: &System): Canceled|OutOfMemory|WriteError!void {
    seed := try HashKey.New(sys.io)
    var counts := coll.IndexMap[str, int].NewKeyed(sys.arena, seed)
    try counts.Reserve(2)
    var scratch := try Arena.New(sys.heap)
    defer scratch.Free()
    for word in ["oak", "elm", "oak"] {
        key := try scratch.Dup(word)
        var e := counts.Entry(&key)
        if count := e.Value() {
            *count += 1
        } else {
            _ = try e.Insert(try sys.arena.Dup(key), 1)
        }
        scratch.Reset()
    }
    for (key, value) in counts.Iter() {
        try sys.Print("{word} {n}\n", (word: *key, n: *value))
    }
}
```

```text
$ mk run counts.mk
oak 2
elm 1
```

`Entry(&key)` hashes and looks up the key once. `Found()` reports whether the key is present, and `Value()` borrows its value as `?mut V`. On a miss, `Insert(k, v)` or `Insert(a, k, v)` appends the pair and returns the new value as `mut V`. It compares the new key with the search key once. An unequal key or an occupied entry panics (code 8). A successful insert makes `Found()` true. On `OutOfMemory` the caller still owns both inputs and can retry on the same entry.

The search key must stay valid until the last use of the entry and its values. The stored key and value must outlive their uses in the map. Only the entry may access the map while that borrow is live. A structural change also needs any live iterators and values borrowed from the map to have expired.

```mk
// verdict: reject E0501
import std.coll

Grow(m: mut coll.HeapIndexMap[int, int], a: &Alloc, k: &int): OutOfMemory!void {
    var entry := m.Entry(k)
    value := try entry.Insert(a, *k, 1)
    try m.Reserve(a, 10) // <- E0501
    *value += 1
}
```

### A sieve in a bitset

```mk
// verdict: ok
import std.coll

// Primes below n by the sieve of Eratosthenes: bit i set means i is composite.
export Main(sys: &System): OutOfMemory|WriteError!void {
    n := 50
    var composite := try coll.Bitset.New(sys.arena, n) // all clear
    var sep := ""
    for i in 2..n {
        if composite.Has(i) {
            continue
        }
        try sys.Print("{sep}{i}", (sep, i))
        sep = " "
        var j := i * i
        for j < n {
            composite.Set(j)
            j += i
        }
    }
    try sys.Print("\n{c} of {n} bits set\n", (c: composite.Count(), n: composite.Len()))
}
```

```text
$ mk run sieve.mk
2 3 5 7 11 13 17 19 23 29 31 37 41 43 47
33 of 50 bits set
```

- The size is fixed at `New`. `Set(50)` here would panic (`bounds`, code 2).

### A heap tree that owns its values

```mk
// verdict: ok
import std.coll

export Main(sys: &System): OutOfMemory|WriteError!void {
    a := sys.heap.Alloc()
    var names := coll.HeapBTree[int, HeapText].New(a)
    defer names.Free(a) // frees every HeapText, then the tree's nodes
    users := [(id: 30, name: "kim"), (id: 10, name: "ada"), (id: 20, name: "ben")]
    for u in users {
        var t := HeapText.New(a)
        onerr t.Free(a)
        try t.Push(a, u.name)
        try names.Set(a, u.id, t) // the tree owns t from here
    }
    var it := names.Iter()
    for e := it.Next() {
        try sys.Print("{k}: {v}\n", (k: *e.key, v: e.value.Str()))
    }
}
```

```text
$ mk run names.mk
10: ada
20: ben
30: kim
```

- `HeapText` is `Free`, so `names.Free(a)` frees each value before the nodes.
- A `Set` that found its key would free the old `HeapText` with `a`.

### Inline lists that spill only when needed

```mk
// verdict: ok
import std.coll

export Main(sys: &System): OutOfMemory|WriteError!void {
    var tiny := coll.SmallList[int, 4].New(sys.arena)
    try tiny.Push(1)
    try tiny.Push(2)
    try tiny.Push(3)
    try sys.Print("inline: len={n}, spilled={s}\n", (n: tiny.Len(), s: tiny.IsSpilled()))

    for x in tiny.IterMut() {
        *x *= 10
    }
    try tiny.Push(40)
    try tiny.Push(50) // passes N = 4 and spills to sys.arena
    try sys.Print("spilled={s}, cap={c}, elems=", (s: tiny.IsSpilled(), c: tiny.Cap()))
    for i in 0..tiny.Len() {
        var sep := ""
        if i > 0 {
            sep = ","
        }
        try sys.Print("{sep}{v}", (sep, v: tiny.AsSlice()[i]))
    }
    try sys.Print("\n")
}
```

```text
$ mk run smalllist.mk
inline: len=3, spilled=false
spilled=true, cap=8, elems=10,20,30,40,50
```

- While `Len() <= N`, elements sit directly inside `tiny` (`IsSpilled() == false`) without allocating.
- `HeapSmallList[T, N]` behaves the same way on an explicit `&Alloc`, frees outgrown heap buffers immediately, and accepts linear elements via `Push`, `Pop`, `Remove`, `Replace`, `FreeEach` and `FreeEmpty`.

### A heap priority queue and growing bitsets

```mk
// verdict: ok
import std.coll

export Main(sys: &System): OutOfMemory|WriteError!void {
    a := sys.heap.Alloc()

    var pq := coll.HeapPriorityQueue[int].New(a)
    defer pq.Free(a)
    try pq.Push(a, 30)
    try pq.Push(a, 10)
    try pq.Push(a, 20)
    for x := pq.Pop() {
        try sys.Print("pop {x}\n", (x))
    }

    var flags := coll.HeapBitset.New(a)
    defer flags.Free(a)
    var extra := coll.HeapBitset.New(a)
    defer extra.Free(a)
    try flags.Reserve(a, 131)
    Assert(flags.Cap() >= 131 && flags.Len() == 0)
    try flags.Set(a, 2)
    try flags.Set(a, 70)
    try extra.Set(a, 70)
    try extra.Set(a, 130)
    try flags.Union(a, &extra)

    var sep := ""
    for bit in flags.IterOnes() {
        try sys.Print("{sep}{bit}", (sep, bit))
        sep = " "
    }
    try sys.Print("\ncount={c}, len={n}\n", (c: flags.Count(), n: flags.Len()))
}
```

```text
$ mk run heapcoll.mk
pop 10
pop 20
pop 30
2 70 130
count=3, len=131
```

### Sets in order and set operations

```mk
// verdict: ok
import std.coll

export Main(sys: &System): OutOfMemory|WriteError!void {
    var a := coll.BTreeSet[int].New(sys.arena)
    var b := coll.BTreeSet[int].New(sys.arena)
    for x in [5, 1, 9, 3, 7] {
        _ = try a.Add(x)
    }
    for x in [3, 4, 5, 6] {
        _ = try b.Add(x)
    }
    again := try a.Add(9) // already a member
    try sys.Print("{n} members, added 9 again: {again}\n", (n: a.Len(), again))
    try sys.Print("least {lo}, greatest {hi}\n", (lo: *a.First().Must(), hi: *a.Last().Must()))
    var both := a.Intersection(&b)
    for x := both.Next() {
        try sys.Print("in both: {x}\n", (x: *x))
    }
    var only := a.Difference(&b)
    for x := only.Next() {
        try sys.Print("only in a: {x}\n", (x: *x))
    }
    var mid := a.Range(&2, &8)
    for x := mid.Next() {
        try sys.Print("in 2..8: {x}\n", (x: *x))
    }
    try sys.Print("disjoint: {d}\n", (d: a.IsDisjoint(&b)))
}
```

```text
$ mk run sets.mk
5 members, added 9 again: false
least 1, greatest 9
in both: 3
in both: 5
only in a: 1
only in a: 7
only in a: 9
in 2..8: 3
in 2..8: 5
in 2..8: 7
disjoint: false
```

- `Add` returns whether the member was new; a present one keeps its place.
- The operations walk both sets at once, in ascending order, and allocate nothing; add what they yield to another set to keep it.

### A hash set on the heap

```mk
// verdict: ok
import std.coll

export Main(sys: &System): OutOfMemory|WriteError!void {
    a := sys.heap.Alloc()
    var seen := coll.HeapSet[str].New(a)
    onerr seen.Free(a)
    var repeats := 0
    for w in ["to", "be", "or", "not", "to", "be"] {
        if !try seen.Add(a, w) {
            repeats += 1
        }
    }
    try sys.Print(
        "{n} distinct, {repeats} repeated, has or: {o}\n",
        (n: seen.Len(), repeats, o: seen.Has(&"or")),
    )
    seen.Free(a)
}
```

```text
$ mk run words.mk
4 distinct, 2 repeated, has or: true
```

- `HeapSet` is linear: `onerr` frees it on the error path, and `Free` at the end.

## API

<!-- api:begin -->
Stability: Stable.

### `BTree`

```
export view struct BTree[K: Ord, V]
```

An ordered map in an arena: Get, Set and Remove in O(log n), and
iteration in key order. K needs Ord. Its nodes live in the arena and
are freed with it; a node emptied by Remove is reused by a later Set,
so a tree that keeps changing does not grow the arena without bound.
The arena frees the entries unconsumed, so the tree holds no linear key
or value: every call that stores one is E0701. A HeapBTree holds them.

### `BTree.Ensure`

```
export BTree[K, V].Ensure(mut self, k: K into self, v: V into self): OutOfMemory!mut V from self
```

- Flows: The result borrows from self.
- Errors: OutOfMemory

Borrows the value of k mutably, inserting v only if k is absent. A hit
keeps the stored entry and drops the supplied k and v. A linear K or V
is E0701. On OutOfMemory the entries are unchanged and the caller keeps
k and v. One O(log n) search, no allocation on a hit. A miss reserves
nodes as Set does, keeping any spares in the arena on failure.

### `BTree.First`

```
export BTree[K, V].First(&self): ?(key: &K, value: &V) from self
```

- Flows: The result borrows from self.

Borrows the entry with the least key, or none when empty. O(log n),
no allocation.

### `BTree.Get`

```
export BTree[K, V].Get(&self, k: &K): ?&V
```

- Flows: The result borrows from self.

The value of k; none when k is absent. O(log n).

### `BTree.GetMut`

```
export BTree[K, V].GetMut(mut self, k: &K): ?mut V
```

- Flows: The result borrows from self.

The value of k, to update in place. O(log n), one descent.

### `BTree.Has`

```
export BTree[K, V].Has(&self, k: &K): bool
```

Whether k is present. O(log n).

### `BTree.Iter`

```
export BTree[K, V].Iter(&self): BTreeIter[K, V]
```

- Flows: The result borrows from self.

Every entry in ascending key order. O(log n) to start, O(1) amortized
a step.

### `BTree.IterMut`

```
export BTree[K, V].IterMut(mut self): BTreeIterMut[K, V] from self
```

- Flows: The result borrows from self.

Every entry in ascending key order with mutable values. O(log n) to
start, O(1) amortized a step.

### `BTree.Last`

```
export BTree[K, V].Last(&self): ?(key: &K, value: &V) from self
```

- Flows: The result borrows from self.

Borrows the entry with the greatest key, or none when empty. O(log n),
no allocation.

### `BTree.Len`

```
export BTree[K, V].Len(&self): int
```

The number of entries. O(1).

### `BTree.New`

```
export BTree[K, V].New(a: &Arena): BTree[K, V]
```

- Flows: The result borrows from a.

An empty BTree in a. O(1) with no allocation until the first insertion.

### `BTree.Range`

```
export BTree[K, V].Range(&self, lo: &K, hi: &K): BTreeIter[K, V] from self
```

- Flows: The result borrows from self.

The entries with lo <= key < hi in ascending order: from lo up to, not
including, hi. Empty unless lo < hi. O(log n) to start, then O(1)
amortized a step.

### `BTree.RangeBounds`

```
export BTree[K, V].RangeBounds(&self, lo: Bound[K], hi: Bound[K]): BTreeIter[K, V] from self
```

- Flows: The result borrows from self.

Borrows entries between lo and hi in ascending order. Each end may be
Included, Excluded or Unbounded. Inverted ends yield nothing and equal
ends require both Included. The iterator borrows only the tree.
O(log n) to start, O(1) amortized per step, no allocation.

### `BTree.RangeBoundsMut`

```
export BTree[K, V].RangeBoundsMut(
    mut self,
    lo: Bound[K],
    hi: Bound[K],
): BTreeIterMut[K, V] from self
```

- Flows: The result borrows from self.

As RangeBounds with mutable values and shared keys. O(log n) to
start, O(1) amortized per step, no allocation.

### `BTree.RangeInclusive`

```
export BTree[K, V].RangeInclusive(&self, lo: &K, hi: &K): BTreeIter[K, V] from self
```

- Flows: The result borrows from self.

Borrows entries with lo <= key <= hi in ascending order. Equal ends
select one key if present. Inverted ends yield nothing. O(log n) to
start, O(1) amortized per step, no allocation.

### `BTree.RangeInclusiveMut`

```
export BTree[K, V].RangeInclusiveMut(mut self, lo: &K, hi: &K): BTreeIterMut[K, V] from self
```

- Flows: The result borrows from self.

As RangeInclusive with mutable values and shared keys. O(log n) to
start, O(1) amortized per step, no allocation.

### `BTree.RangeMut`

```
export BTree[K, V].RangeMut(mut self, lo: &K, hi: &K): BTreeIterMut[K, V] from self
```

- Flows: The result borrows from self.

The entries with lo <= key < hi in ascending order with mutable values.
Empty unless lo < hi. O(log n) to start, then O(1) amortized a step.

### `BTree.Remove`

```
export BTree[K, V].Remove(mut self, k: &K): ?V
```

- Flows: The result borrows what self refers to; self is free after the call.

The value of k, removed; none when k is absent. The stored key is
dropped, so K may not be linear (E0701 at the call). O(log n); it
allocates nothing, and a node it empties is kept for the next split.

### `BTree.Replace`

```
export BTree[K, V].Replace(mut self, k: K into self, v: V into self): OutOfMemory!?V
```

- Flows: The result borrows from v. The result borrows what self refers to; self is free after the call.
- Errors: OutOfMemory

Stores v under k and returns the old value, or none when k was absent.
A present key keeps the stored key and drops the given k, so K may not
be linear (E0701 at the call); nor may V, since the arena would free the
stored v unconsumed (E0701, naming HeapBTree). Fails with OutOfMemory as
Set does, and then k and v are not consumed. O(log n) nodes and
O(B log n) compares; allocates at most one node per level, and nothing
for a present key.

### `BTree.Set`

```
export BTree[K, V].Set(mut self, k: K into self, v: V into self): OutOfMemory!void
```

- Errors: OutOfMemory

Stores v under k. A present key keeps the stored key and gets v; the
given key and the old value are dropped, so neither K nor V may be
linear (E0701 at the call, which names HeapBTree). Fails with
OutOfMemory when a node split needs a node the arena cannot give; the
nodes are allocated before anything moves, so k and v are then not
consumed. O(log n) nodes and O(B log n) compares, where B, from 6 to
16, depends on the sizes of K and V; allocates at most one node per
level.

### `BTreeIter`

```
export view struct BTreeIter[K, V]
```

The entries of a BTree or HeapBTree in ascending key order, made by
Iter, Range, RangeInclusive and RangeBounds.

### `BTreeIter.Next`

```
export BTreeIter[K, V].Next(mut self): ?(key: &K, value: &V) from self.tree
```

- Flows: The result borrows what self.tree refers to; self is free after the call.

The next entry, or none after the last. O(1) amortized.

### `BTreeIterMut`

```
export view struct BTreeIterMut[K, V]
```

The entries of a BTree or HeapBTree in ascending key order with mutable
values, made by IterMut, RangeMut, RangeInclusiveMut and RangeBoundsMut.

### `BTreeIterMut.Next`

```
export BTreeIterMut[K, V].Next(mut self): ?(key: &K, value: mut V) from self.tree
```

- Flows: The result borrows what self.tree refers to; self is free after the call.

The next entry with a shared key and mutable value, or none after the
last. O(1) amortized.

### `BTreeSet`

```
export view struct BTreeSet[T: Ord]
```

An ordered set in an arena: Add, Has and Remove in O(log n), iteration
in ascending order, and the set operations in one merged pass. T needs
Ord. Its nodes live in the arena and are freed with it; a node emptied
by Remove is reused by a later Add. The arena frees the members
unconsumed, so the set holds no linear member: Add of one is E0701 at
the call. A HeapSet holds them.

### `BTreeSet.Add`

```
export BTreeSet[T].Add(mut self, x: T into self): OutOfMemory!bool
```

- Errors: OutOfMemory

Adds x and returns true when it was not a member. When it was, the
stored member stays and x is dropped. A call with a linear T is E0701,
since the arena would free the member unconsumed; the diagnostic names
HeapSet. Fails with
OutOfMemory when a node split needs a node the arena cannot give; the
nodes are allocated before anything moves, so x is then not consumed
and the set is unchanged. O(log n) nodes and O(B log n) compares;
allocates at most one node per level.

### `BTreeSet.Difference`

```
export BTreeSet[T].Difference(&self, other: &BTreeSet[T]): BTreeSetOpIter[T] from self, other
```

- Flows: The result borrows from self and other.

The members of self that are not members of other, in ascending order.
Lazy, as Union.

### `BTreeSet.First`

```
export BTreeSet[T].First(&self): ?&T from self
```

- Flows: The result borrows from self.

The least member; none when the set is empty. O(log n).

### `BTreeSet.Has`

```
export BTreeSet[T].Has(&self, x: &T): bool
```

Whether x is a member. O(log n).

### `BTreeSet.Intersection`

```
export BTreeSet[T].Intersection(&self, other: &BTreeSet[T]): BTreeSetOpIter[T] from self, other
```

- Flows: The result borrows from self and other.

The members of both self and other, in ascending order, yielded from
self. Lazy, as Union.

### `BTreeSet.IsDisjoint`

```
export BTreeSet[T].IsDisjoint(&self, other: &BTreeSet[T]): bool
```

Whether self and other share no member. O(n + m) compares, stopping at
the first shared member.

### `BTreeSet.IsSubset`

```
export BTreeSet[T].IsSubset(&self, other: &BTreeSet[T]): bool
```

Whether every member of self is a member of other. O(n + m) compares,
stopping at the first member other lacks; false at once when self has
more members.

### `BTreeSet.Iter`

```
export BTreeSet[T].Iter(&self): BTreeSetIter[T]
```

- Flows: The result borrows from self.

Every member in ascending order. O(log n) to start, O(1) amortized a
step.

### `BTreeSet.Last`

```
export BTreeSet[T].Last(&self): ?&T from self
```

- Flows: The result borrows from self.

The greatest member; none when the set is empty. O(log n).

### `BTreeSet.Len`

```
export BTreeSet[T].Len(&self): int
```

The number of members. O(1).

### `BTreeSet.New`

```
export BTreeSet[T].New(a: &Arena): BTreeSet[T]
```

- Flows: The result borrows from a.

An empty BTreeSet in a. O(1); allocates nothing until the first Add.

### `BTreeSet.Range`

```
export BTreeSet[T].Range(&self, lo: &T, hi: &T): BTreeSetIter[T] from self
```

- Flows: The result borrows from self.

The members x with lo <= x < hi in ascending order. Empty unless
lo < hi. O(log n) to start, then O(1) amortized a step.

### `BTreeSet.Remove`

```
export BTreeSet[T].Remove(mut self, x: &T): bool
```

Removes x and returns whether it was a member; the stored member is
dropped, so a call with a linear T is E0701. O(log n); it allocates
nothing, and a node it empties is kept for the next split.

### `BTreeSet.SymmetricDifference`

```
export BTreeSet[T].SymmetricDifference(
    &self,
    other: &BTreeSet[T],
): BTreeSetOpIter[T] from self, other
```

- Flows: The result borrows from self and other.

The members of exactly one of self and other, in ascending order. Lazy,
as Union.

### `BTreeSet.Take`

```
export BTreeSet[T].Take(mut self, x: &T): ?T
```

- Flows: The result borrows what self refers to; self is free after the call. The result borrows what x refers to; x is free after the call.

Removes x's member and returns it; none when x is not a member.
O(log n); it allocates nothing.

### `BTreeSet.Union`

```
export BTreeSet[T].Union(&self, other: &BTreeSet[T]): BTreeSetOpIter[T] from self, other
```

- Flows: The result borrows from self and other.

The members of self or other, each once, in ascending order; a member
of both is yielded from self. Lazy: O(n + m) compares for the whole
walk, and it allocates nothing.

### `BTreeSetIter`

```
export view struct BTreeSetIter[T]
```

The members of a BTreeSet in ascending order, made by Iter and Range.

### `BTreeSetIter.Next`

```
export BTreeSetIter[T].Next(mut self): ?&T from self.tree
```

- Flows: The result borrows what self.tree refers to; self is free after the call.

The next member, or none after the last. O(1) amortized.

### `BTreeSetOpIter`

```
export view struct BTreeSetOpIter[T: Ord]
```

The members of one of the four operations on two ordered sets, in
ascending order, made by Union, Intersection, Difference and
SymmetricDifference. Both sets stay borrowed while it lives.

### `BTreeSetOpIter.Next`

```
export BTreeSetOpIter[T].Next(mut self): ?&T from self.a, self.b
```

- Flows: The result borrows what self.a refers to; self is free after the call. The result borrows what self.b refers to; self is free after the call.

The next member of the operation, or none after the last. O(1)
amortized a member of either set it passes.

### `Bitset`

```
export view struct Bitset
```

A set of small integers: a fixed number of bits, numbered from 0 to
Len() - 1 and all clear at New, in 64-bit words in an arena. Set,
Remove and Has are O(1); Count is O(Len() / 64).

### `Bitset.ClearAll`

```
export Bitset.ClearAll(mut self)
```

Clears every bit in place a word at a time. O(Len() / 64).

### `Bitset.Count`

```
export Bitset.Count(&self): int
```

The number of set bits, counted a word at a time. O(Len() / 64);
allocates nothing.

### `Bitset.Difference`

```
export Bitset.Difference(mut self, other: &Bitset)
```

Clears the bits also set in other. Preserves Len() even when the two
lengths differ. O(words in the shorter set). Allocates nothing.

### `Bitset.Has`

```
export Bitset.Has(&self, i: int): bool
```

Whether bit i is set; panics (code 2) unless 0 <= i < Len(). O(1).

### `Bitset.IterOnes`

```
export Bitset.IterOnes(&self): BitsetIterOnes from self
```

- Flows: The result borrows from self.

An iterator over all set bit indices in ascending order. O(1); allocates
nothing.

### `Bitset.Len`

```
export Bitset.Len(&self): int
```

The number of bits, set or not, fixed at New. O(1).

### `Bitset.New`

```
export Bitset.New(a: &Arena, bits: int): OutOfMemory!Bitset
```

- Flows: The result borrows from a.
- Errors: OutOfMemory

A Bitset of bits bits, all clear. Fails with OutOfMemory when a cannot
give the ceil(bits / 64) words; panics (code 2) when bits < 0.
O(bits / 64); allocates the words, zero-filled, from a.

### `Bitset.NextSetBit`

```
export Bitset.NextSetBit(&self, start: int): ?int
```

The first set bit at or after start, or none if there is no such bit.
Panics (code 2) for negative start. O(words scanned). Allocates nothing.

### `Bitset.Remove`

```
export Bitset.Remove(mut self, i: int)
```

Clears bit i; panics (code 2) unless 0 <= i < Len(). O(1).

### `Bitset.Set`

```
export Bitset.Set(mut self, i: int)
```

Sets bit i; panics (code 2) unless 0 <= i < Len(). O(1).

### `BitsetIterOnes`

```
export view struct BitsetIterOnes
```

An iterator over the indices of set bits in a Bitset or HeapBitset in
ascending order, stepping via Ctz64.

### `BitsetIterOnes.Next`

```
export BitsetIterOnes.Next(mut self): ?int
```

The next set bit index in ascending order, or none after the last.
Steps one set bit per call via Ctz64; allocates nothing.

### `Bound`

```
export enum Bound[K]
```

One end of a B-tree range. Included keeps an equal key, Excluded skips
it and Unbounded leaves that end open. The key is borrowed only while
the range is constructed.

Variants:

- `Unbounded`
- `Included(key: &K)`
- `Excluded(key: &K)`

### `Deque`

```
export view struct Deque[T]
```

A double-ended queue in an arena: push and pop at either end, and
index from the front, each O(1) (a push amortized). Its storage lives
in the arena and is freed with it, its elements unconsumed, so it holds
no linear value: Push and PushFront of one are E0701. A HeapDeque holds
one.

### `Deque.AsSlices`

```
export Deque[T].AsSlices(&self): (front: []T, back: []T) from self
```

- Flows: The result borrows from self.

Views the deque's elements as one or two contiguous slices from front to
back (second slice is empty unless the ring wraps). O(1); allocates
nothing.

### `Deque.Cap`

```
export Deque[T].Cap(&self): int
```

The number of values the ring holds before a push must grow it, a power
of two or 0. O(1).

### `Deque.Clear`

```
export Deque[T].Clear(mut self)
```

Empties the deque while keeping its buffer for reuse. O(Len()).

### `Deque.Get`

```
export Deque[T].Get(&self, i: int): ?&T
```

- Flows: The result borrows from self.

The i-th value from the front; none unless 0 <= i < Len(). O(1).

### `Deque.GetMut`

```
export Deque[T].GetMut(mut self, i: int): ?mut T
```

- Flows: The result borrows from self.

The i-th value from the front, writable; none unless 0 <= i < Len().
It never panics, as Slice.GetMut. O(1).

### `Deque.Iter`

```
export Deque[T].Iter(&self): DequeIter[T] from self
```

- Flows: The result borrows from self.

Iterates the elements from front to back. O(1); allocates nothing.

### `Deque.IterMut`

```
export Deque[T].IterMut(mut self): DequeIterMut[T] from self
```

- Flows: The result borrows from self.

Iterates the elements from front to back with mutable references, yielding
each element once as `mut T`. O(1); allocates nothing.

### `Deque.Len`

```
export Deque[T].Len(&self): int
```

The number of values. O(1).

### `Deque.New`

```
export Deque[T].New(a: &Arena): Deque[T]
```

- Flows: The result borrows from a.

An empty Deque in a. O(1); allocates nothing until the first push.

### `Deque.Pop`

```
export Deque[T].Pop(mut self): ?T
```

- Flows: The result borrows what self refers to; self is free after the call.

The back value, removed; none when empty. O(1).

### `Deque.PopFront`

```
export Deque[T].PopFront(mut self): ?T
```

- Flows: The result borrows what self refers to; self is free after the call.

The front value, removed; none when empty. O(1).

### `Deque.Push`

```
export Deque[T].Push(mut self, x: T into self): OutOfMemory!void
```

- Errors: OutOfMemory

Appends x at the back. Fails with OutOfMemory when the deque is full
and the arena cannot double its capacity; the deque grows before it
takes x, so x is consumed only on success. Amortized O(1); a growth
allocates twice the capacity from the arena and leaves the old buffer
to it. T may not be linear (E0701 at the call, which names HeapDeque).

### `Deque.PushFront`

```
export Deque[T].PushFront(mut self, x: T into self): OutOfMemory!void
```

- Errors: OutOfMemory

Prepends x at the front, as Push; T may not be linear (E0701 at the
call, which names HeapDeque). Amortized O(1).

### `Deque.Reserve`

```
export Deque[T].Reserve(mut self, n: int): OutOfMemory!void
```

- Errors: OutOfMemory

Makes room for n more values, so the next n pushes at either end take no
growth: afterwards Cap() >= Len() + n. When the room is missing the ring
grows to the smallest power of two that holds Len() + n, in place when
its buffer is the arena's last block, else into a new buffer that leaves
the old one to the arena. Panics (code 2) when n < 0. OutOfMemory when
the arena cannot grow the ring, or no int counts that many values, and
then the deque is unchanged. O(1) when the room is there, else a copy of
at most Len() values.

### `Deque.ShrinkToFit`

```
export Deque[T].ShrinkToFit(mut self)
```

Gives the spare capacity back to the arena when the buffer is its last
block: the values move to the start of the buffer, in order, and it
shrinks to the smallest power of two that holds them (no buffer when the
deque is empty). Otherwise the arena could not reuse the bytes, and the
deque keeps its capacity. O(Len()); allocates nothing.

### `Deque.WithCapacity`

```
export Deque[T].WithCapacity(a: &Arena, n: int): OutOfMemory!Deque[T]
```

- Flows: The result borrows from a.
- Errors: OutOfMemory

An empty Deque in a with room for n values, so n pushes at either end
take no growth: its capacity is the smallest power of two at or above n
(0 for n = 0). Panics (code 2) when n < 0. OutOfMemory when the arena
cannot give the buffer. O(1); allocates the buffer from a when n > 0.

### `DequeIter`

```
export view struct DequeIter[T]
```

A shared iterator over the elements of a Deque or HeapDeque from front
to back; made by Iter.

### `DequeIter.Next`

```
export DequeIter[T].Next(mut self): ?&T from self.ring
```

- Flows: The result borrows what self.ring refers to; self is free after the call.

The next element reference from front to back, or none after the last.
O(1); allocates nothing.

### `DequeIterMut`

```
export view struct DequeIterMut[T]
```

A mutable iterator over the elements of a Deque or HeapDeque from front
to back, yielding each element once as `mut T`; made by IterMut.

### `DequeIterMut.Next`

```
export DequeIterMut[T].Next(mut self): ?mut T from self.ptr
```

- Flows: The result borrows what self.ptr refers to; self is free after the call.

The next element as `mut T` from front to back, or none after the last.
O(1); allocates nothing.

### `FixedRing`

```
export struct FixedRing[T: Plain, const N: int]
```

A FIFO with N inline slots, including when N is zero. TryPush rejects
excess input and Overwrite evicts the oldest value. T must be Plain.
Copying the ring copies all N slots, including inactive ones.

### `FixedRing.AsSlices`

```
export FixedRing[T, N].AsSlices(&self): (front: []T, back: []T) from self
```

- Flows: The result borrows from self.

Borrows the values in FIFO order, front then back. The back slice
is empty unless the ring wraps. Finish using both slices before
mutation. O(1), no allocation.

### `FixedRing.Clear`

```
export FixedRing[T, N].Clear(mut self)
```

Empties the ring without erasing the slots. O(1), no allocation.

### `FixedRing.Get`

```
export FixedRing[T, N].Get(&self, i: int): ?&T from self
```

- Flows: The result borrows from self.

Borrows value i from the front, or none unless 0 <= i < Len().
Finish using the reference before mutation. O(1), no allocation.

### `FixedRing.Len`

```
export FixedRing[T, N].Len(&self): int
```

The number of live values, from 0 to N. O(1), no allocation.

### `FixedRing.New`

```
export FixedRing[T, N].New(slots: [N]T): FixedRing[T, N]
```

- Flows: The result borrows from slots.

An empty ring using a copy of slots. The initial values never appear
in the queue. O(N) to copy them, no allocation.

### `FixedRing.Overwrite`

```
export FixedRing[T, N].Overwrite(mut self, x: T into self): ?T
```

- Flows: The result borrows from x. The result borrows what self refers to; self is free after the call.

Appends x, returning the displaced front value if full or none if
there was room. At capacity zero returns some(x) and stays empty.
O(1), no allocation.

### `FixedRing.PopFront`

```
export FixedRing[T, N].PopFront(mut self): ?T
```

- Flows: The result borrows what self refers to; self is free after the call.

Removes and returns the oldest value, or none when empty. The slot
keeps its bytes until reused. O(1), no allocation.

### `FixedRing.TryPush`

```
export FixedRing[T, N].TryPush(mut self, x: T into self): ?T from x
```

- Flows: The result borrows from x.

Appends x and returns none. When full, including at capacity zero,
returns some(x) and leaves the queue unchanged. O(1), no allocation.

### `HeapBTree`

```
export linear view struct HeapBTree[K: Ord, V]
```

An ordered map on an allocator, with the operations of BTree. It is
linear: give it back with Free, FreeEmpty or FreeEach. It is Send and
Share when K and V are.

### `HeapBTree.Ensure`

```
export HeapBTree[K, V].Ensure(
    mut self,
    a: &Alloc,
    k: K into self,
    v: V into self,
): OutOfMemory!mut V from self
```

- Flows: The result borrows from self.
- Errors: OutOfMemory

Borrows the value of k mutably, inserting v only if k is absent. A hit
keeps the stored entry and frees the supplied k and v with a. A linear
K or V must implement Free (E0701). If only V lacks Free, use GetMut
to borrow an existing value. Replace installs the new value and returns
the old one, freeing the incoming key on a hit.
Panics (code 12) on a different allocator. OutOfMemory leaves the tree
unchanged, frees any new nodes and leaves k and v with the caller.
One O(log n) search, no node allocation on a hit. A miss reserves
nodes as Set does.

### `HeapBTree.First`

```
export HeapBTree[K, V].First(&self): ?(key: &K, value: &V) from self
```

- Flows: The result borrows from self.

Borrows the entry with the least key, or none when empty. O(log n),
no allocation.

### `HeapBTree.FreeEach`

```
export HeapBTree[K, V].FreeEach(self, a: &Alloc, const release: fn(K, V))
```

Hands every key and value to release, in key order, then frees every
node. Use it for keys or values that are linear and not Free. Panics
(code 12) when a is not the allocator given to New. release may
capture locals and must consume its arguments. O(n) calls of release.

### `HeapBTree.FreeEmpty`

```
export HeapBTree[K, V].FreeEmpty(self, a: &Alloc)
```

Frees the nodes of an empty tree. Panics (code 11) when it holds an
entry, and (code 12) when a is not the allocator given to New.
O(spare nodes).

### `HeapBTree.Get`

```
export HeapBTree[K, V].Get(&self, k: &K): ?&V
```

- Flows: The result borrows from self.

The value of k; none when k is absent. O(log n).

### `HeapBTree.GetMut`

```
export HeapBTree[K, V].GetMut(mut self, k: &K): ?mut V
```

- Flows: The result borrows from self.

The value of k, to update in place. O(log n), one descent.

### `HeapBTree.Has`

```
export HeapBTree[K, V].Has(&self, k: &K): bool
```

Whether k is present. O(log n).

### `HeapBTree.Iter`

```
export HeapBTree[K, V].Iter(&self): BTreeIter[K, V]
```

- Flows: The result borrows from self.

Every entry in ascending key order, as BTree.Iter.

### `HeapBTree.IterMut`

```
export HeapBTree[K, V].IterMut(mut self): BTreeIterMut[K, V] from self
```

- Flows: The result borrows from self.

Every entry in ascending key order with mutable values, as BTree.IterMut.

### `HeapBTree.Last`

```
export HeapBTree[K, V].Last(&self): ?(key: &K, value: &V) from self
```

- Flows: The result borrows from self.

Borrows the entry with the greatest key, or none when empty. O(log n),
no allocation.

### `HeapBTree.Len`

```
export HeapBTree[K, V].Len(&self): int
```

The number of entries. O(1).

### `HeapBTree.New`

```
export HeapBTree[K, V].New(a: &Alloc): HeapBTree[K, V]
```

- Flows: The result borrows from a.

An empty HeapBTree on a. O(1) with no allocation until the first insertion.

### `HeapBTree.Range`

```
export HeapBTree[K, V].Range(&self, lo: &K, hi: &K): BTreeIter[K, V] from self
```

- Flows: The result borrows from self.

The entries with lo <= key < hi in ascending order, as BTree.Range.

### `HeapBTree.RangeBounds`

```
export HeapBTree[K, V].RangeBounds(&self, lo: Bound[K], hi: Bound[K]): BTreeIter[K, V] from self
```

- Flows: The result borrows from self.

Borrows entries in ascending order as BTree.RangeBounds. The iterator
borrows only the tree. O(log n) to start, O(1) amortized per step,
no allocation.

### `HeapBTree.RangeBoundsMut`

```
export HeapBTree[K, V].RangeBoundsMut(
    mut self,
    lo: Bound[K],
    hi: Bound[K],
): BTreeIterMut[K, V] from self
```

- Flows: The result borrows from self.

As RangeBounds with mutable values and shared keys. O(log n) to
start, O(1) amortized per step, no allocation.

### `HeapBTree.RangeInclusive`

```
export HeapBTree[K, V].RangeInclusive(&self, lo: &K, hi: &K): BTreeIter[K, V] from self
```

- Flows: The result borrows from self.

Borrows entries with lo <= key <= hi as BTree.RangeInclusive.
O(log n) to start, O(1) amortized per step, no allocation.

### `HeapBTree.RangeInclusiveMut`

```
export HeapBTree[K, V].RangeInclusiveMut(mut self, lo: &K, hi: &K): BTreeIterMut[K, V] from self
```

- Flows: The result borrows from self.

As RangeInclusive with mutable values and shared keys. O(log n) to
start, O(1) amortized per step, no allocation.

### `HeapBTree.RangeMut`

```
export HeapBTree[K, V].RangeMut(mut self, lo: &K, hi: &K): BTreeIterMut[K, V] from self
```

- Flows: The result borrows from self.

The entries with lo <= key < hi in ascending order with mutable values,
as BTree.RangeMut.

### `HeapBTree.Remove`

```
export HeapBTree[K, V].Remove(mut self, k: &K): ?V
```

- Flows: The result borrows what self refers to; self is free after the call.

The value of k, removed, as BTree.Remove: K may not be linear (E0701
at the call). It takes no allocator, so a node it empties is kept for
the next split or for Free. O(log n).

### `HeapBTree.Replace`

```
export HeapBTree[K, V].Replace(
    mut self,
    a: &Alloc,
    k: K into self,
    v: V into self,
): OutOfMemory!?V
```

- Flows: The result borrows from v. The result borrows what self refers to; self is free after the call.
- Errors: OutOfMemory

Stores v under k and returns the old value, or none when k was absent,
as BTree.Replace, except that for a present key the given key is freed
with a. So K must be not linear or Free (E0701 at the call); V may be
anything. Panics (code 12) when a is not the allocator given to New;
it checks only when it allocates a node. Fails with OutOfMemory as Set
does, and then k and v are not consumed. O(log n); allocates at most
one node per level.

### `HeapBTree.Set`

```
export HeapBTree[K, V].Set(mut self, a: &Alloc, k: K into self, v: V into self): OutOfMemory!void
```

- Errors: OutOfMemory

Stores v under k, as BTree.Set, except that for a present key the old
value and the given key are freed with a, as HeapMap.Set does. Each
linear K or V must implement Free (E0701). If only V lacks Free,
Replace hands the old value back to you. It still frees the incoming
key. A node allocation checks a against the allocator passed to New
and panics with code 12 on a mismatch. O(log n), at most one new
node per level.

### `HeapBitset`

```
export linear view struct HeapBitset
```

A dynamically growing set of small integers backed by an explicit heap
Alloc, in 64-bit words. Outgrown word buffers are freed immediately on
growth. Linear: end it with Free.

### `HeapBitset.Cap`

```
export HeapBitset.Cap(&self): int
```

The largest bit length that fits without growth, rounded to whole
words and capped at the largest int. O(1). Allocates nothing.

### `HeapBitset.ClearAll`

```
export HeapBitset.ClearAll(mut self)
```

Clears every bit in place a word at a time, preserving Len() and
capacity. O(Len() / 64).

### `HeapBitset.Count`

```
export HeapBitset.Count(&self): int
```

The number of set bits, counted a word at a time. O(Len() / 64).

### `HeapBitset.Difference`

```
export HeapBitset.Difference(mut self, other: &HeapBitset)
```

Clears the bits also set in other. Preserves Len() and Cap() even when
the lengths differ. O(words in the shorter set). Allocates nothing.

### `HeapBitset.Has`

```
export HeapBitset.Has(&self, i: int): bool
```

Whether bit i is set; false when i >= Len(). Panics (code 2) when i < 0.
O(1).

### `HeapBitset.Intersect`

```
export HeapBitset.Intersect(mut self, other: &HeapBitset)
```

Intersects other into self at word granularity, clearing bits absent in
other. O(Len() / 64).

### `HeapBitset.IterOnes`

```
export HeapBitset.IterOnes(&self): BitsetIterOnes from self
```

- Flows: The result borrows from self.

An iterator over all set bit indices in ascending order, using Ctz64.
O(1); allocates nothing.

### `HeapBitset.Len`

```
export HeapBitset.Len(&self): int
```

The current logical bit length (highest reachable index + 1, or set via
Resize). O(1).

### `HeapBitset.New`

```
export HeapBitset.New(a: &Alloc): HeapBitset
```

- Flows: The result borrows from a.

An empty dynamically growing bitset backed by a. Panics (code 12) on
growth or Free with another allocator. O(1); allocates nothing until
growth.

### `HeapBitset.NextSetBit`

```
export HeapBitset.NextSetBit(&self, start: int): ?int
```

The first set bit at or after start, or none if there is no such bit.
Panics (code 2) for negative start. O(words scanned). Allocates nothing.

### `HeapBitset.Remove`

```
export HeapBitset.Remove(mut self, i: int)
```

Clears bit i; no-op when i >= Len(). Panics (code 2) when i < 0. O(1).

### `HeapBitset.Reserve`

```
export HeapBitset.Reserve(mut self, a: &Alloc, n: int): OutOfMemory!void
```

- Errors: OutOfMemory

Makes room for n more bits without changing Len() or the bits. On
success Cap() >= Len() + n. Panics for negative n (code 2) or growth
with another allocator (code 12). OutOfMemory if the sum overflows
or growth fails, leaving self unchanged. O(1) when the room is there.
Otherwise grows in place or copies the live words and frees the old buffer.

### `HeapBitset.Resize`

```
export HeapBitset.Resize(mut self, a: &Alloc, bits: int): OutOfMemory!void
```

- Errors: OutOfMemory

Resizes the bitset to bits bits, zero-initializing new bits or clearing
truncated bits. Panics (code 2) when bits < 0, or (code 12) on wrong
allocator when growing. O(max(Len(), bits) / 64).

### `HeapBitset.Set`

```
export HeapBitset.Set(mut self, a: &Alloc, i: int): OutOfMemory!void
```

- Errors: OutOfMemory

Sets bit i, dynamically growing the bitset with a if i >= Len(). Panics
(code 2) when i < 0, or (code 12) on wrong allocator when growing.
OutOfMemory if i + 1 overflows or growth fails, leaving self unchanged.
O(1) within Len(), amortized O(1) for successive indices. A jump past
Len() zeroes new words and a relocation copies the live words.

### `HeapBitset.Union`

```
export HeapBitset.Union(mut self, a: &Alloc, other: &HeapBitset): OutOfMemory!void
```

- Errors: OutOfMemory

Unions other into self at word granularity, growing self with a if
other.Len() > self.Len(). Panics (code 12) when a is not the owner on
growth. O(max(Len(), other.Len()) / 64).

### `HeapDeque`

```
export linear view struct HeapDeque[T]
```

A double-ended queue on an allocator, with the operations of Deque
except GetMut.
It is linear: give it back with Free, FreeEmpty or FreeEach. It is
Send and Share when T is.

### `HeapDeque.AsSlices`

```
export HeapDeque[T].AsSlices(&self): (front: []T, back: []T) from self
```

- Flows: The result borrows from self.

Views the deque's elements as one or two contiguous slices from front to
back (second slice is empty unless the ring wraps). O(1); allocates
nothing.

### `HeapDeque.Cap`

```
export HeapDeque[T].Cap(&self): int
```

The number of values the ring holds before a push must grow it, a power
of two or 0. O(1).

### `HeapDeque.Clear`

```
export HeapDeque[T].Clear(mut self)
```

Empties the deque while keeping its buffer. A deque holding linear
elements panics (code 11) rather than drop them. O(Len()).

### `HeapDeque.FreeEach`

```
export HeapDeque[T].FreeEach(self, a: &Alloc, const release: fn(T))
```

Hands every element to release, front to back, then frees the buffer.
Use it for elements that are linear and not Free. Panics (code 12) when
a is not the allocator given to New. release may capture locals and
must consume its argument. O(n) calls of release.

### `HeapDeque.FreeEmpty`

```
export HeapDeque[T].FreeEmpty(self, a: &Alloc)
```

Frees the buffer of an empty deque. Panics (code 11) when it holds an
element, and (code 12) when a is not the allocator given to New. O(1).

### `HeapDeque.Get`

```
export HeapDeque[T].Get(&self, i: int): ?&T
```

- Flows: The result borrows from self.

The i-th value from the front; none unless 0 <= i < Len(). O(1).

### `HeapDeque.GetMut`

```
export HeapDeque[T].GetMut(mut self, i: int): ?mut T
```

- Flows: The result borrows from self.

The i-th value from the front, writable; none unless 0 <= i < Len(). O(1).

### `HeapDeque.Iter`

```
export HeapDeque[T].Iter(&self): DequeIter[T] from self
```

- Flows: The result borrows from self.

Iterates the elements from front to back. O(1); allocates nothing.

### `HeapDeque.IterMut`

```
export HeapDeque[T].IterMut(mut self): DequeIterMut[T] from self
```

- Flows: The result borrows from self.

Iterates the elements from front to back with mutable references, yielding
each element once as `mut T`. O(1); allocates nothing.

### `HeapDeque.Len`

```
export HeapDeque[T].Len(&self): int
```

The number of values. O(1).

### `HeapDeque.New`

```
export HeapDeque[T].New(a: &Alloc): HeapDeque[T]
```

- Flows: The result borrows from a.

An empty HeapDeque on a. O(1); allocates nothing until the first push.

### `HeapDeque.Pop`

```
export HeapDeque[T].Pop(mut self): ?T
```

- Flows: The result borrows what self refers to; self is free after the call.

The back value, removed; none when empty. O(1).

### `HeapDeque.PopFront`

```
export HeapDeque[T].PopFront(mut self): ?T
```

- Flows: The result borrows what self refers to; self is free after the call.

The front value, removed; none when empty. O(1).

### `HeapDeque.Push`

```
export HeapDeque[T].Push(mut self, a: &Alloc, x: T into self): OutOfMemory!void
```

- Errors: OutOfMemory

Appends x at the back, as Deque.Push, growing with a. A growth frees
the old buffer, and panics (code 12) when a is not the allocator given
to New; a push with room does not look at a. Amortized O(1).

### `HeapDeque.PushFront`

```
export HeapDeque[T].PushFront(mut self, a: &Alloc, x: T into self): OutOfMemory!void
```

- Errors: OutOfMemory

Prepends x at the front, as Push. Amortized O(1).

### `HeapDeque.Reserve`

```
export HeapDeque[T].Reserve(mut self, a: &Alloc, n: int): OutOfMemory!void
```

- Errors: OutOfMemory

Makes room for n more values, as Deque.Reserve: afterwards Cap() >=
Len() + n. A Reserve that grows checks that a is the allocator given to
New (code 12 otherwise), grows in place when a can, else moves the
values to a new buffer and frees the old one; one that has the room does
not look at a. Panics (code 2) when n < 0. OutOfMemory when a cannot
grow the ring, or no int counts that many values, and then the deque is
unchanged. O(1) when the room is there, else a copy of at most Len()
values.

### `HeapDeque.ShrinkToFit`

```
export HeapDeque[T].ShrinkToFit(mut self, a: &Alloc)
```

Shrinks the ring to the smallest power of two that holds the values, in
order: in place when a can, else into a new buffer, freeing the old one;
an empty deque frees its buffer. When a cannot give the new buffer the
deque keeps its own. A deque that already fits does not look at a;
otherwise a must be the allocator given to New (code 12 otherwise).
O(Len()).

### `HeapDeque.WithCapacity`

```
export HeapDeque[T].WithCapacity(a: &Alloc, n: int): OutOfMemory!HeapDeque[T]
```

- Flows: The result borrows from a.
- Errors: OutOfMemory

An empty HeapDeque on a with room for n values, as Deque.WithCapacity.
Panics (code 2) when n < 0. OutOfMemory when a cannot give the buffer,
and then nothing is allocated. O(1); allocates the buffer from a when
n > 0.

### `HeapIndexMap`

```
export linear view struct HeapIndexMap[K: Hash + Eq, V]
```

An insertion-ordered hash map on an allocator, with the operations of
IndexMap. It remembers its allocator, and an allocation or free with
another one panics (code 12). It is linear: give it back with Free,
FreeEmpty or FreeEach. It is Send and Share when K and V are.

### `HeapIndexMap.Cap`

```
export HeapIndexMap[K, V].Cap(&self): int
```

Capacity in positions, including removed positions until the next
packing or growth. O(1), no allocation.

### `HeapIndexMap.Ensure`

```
export HeapIndexMap[K, V].Ensure(
    mut self,
    a: &Alloc,
    k: K into self,
    v: V into self,
): OutOfMemory!mut V from self
```

- Flows: The result borrows from self.
- Errors: OutOfMemory

The value for k, writable, inserting v last first when k is absent. When
k is present the given k and v are released with a, as Set releases
them. OutOfMemory as Set. Expected O(1); growth as Set.

### `HeapIndexMap.Entry`

```
export HeapIndexMap[K, V].Entry(mut self, k: &K): HeapIndexMapEntry[K, V] from self, k
```

- Flows: The result borrows from self and k.

Finds k or the place to insert an equal key. One hash and one lookup,
expected O(1), worst O(capacity). Allocates nothing.

### `HeapIndexMap.FreeEach`

```
export HeapIndexMap[K, V].FreeEach(self, a: &Alloc, const release: fn(K, V))
```

Hands every key and value to release, in insertion order, then frees the
arrays with the map's own allocator a (code 12 when it is another).
release may capture and must consume its arguments. Every used position
is read, plus Len() calls of release.

### `HeapIndexMap.FreeEmpty`

```
export HeapIndexMap[K, V].FreeEmpty(self, a: &Alloc)
```

Frees the arrays of an empty map, with the map's own allocator a. Panics
(code 11) when the map still holds an entry, and (code 12) when a is not
the map's allocator. It ends a map whose contents are linear and not
Free, after every entry is removed. O(1).

### `HeapIndexMap.Get`

```
export HeapIndexMap[K, V].Get(&self, k: &K): ?&V
```

- Flows: The result borrows from self.

The value stored for k, or none. Expected O(1); allocates nothing.

### `HeapIndexMap.GetMut`

```
export HeapIndexMap[K, V].GetMut(mut self, k: &K): ?mut V
```

- Flows: The result borrows from self.

The value stored for k, writable in place, or none. Expected O(1);
allocates nothing.

### `HeapIndexMap.Has`

```
export HeapIndexMap[K, V].Has(&self, k: &K): bool
```

Whether k is present. Expected O(1); allocates nothing.

### `HeapIndexMap.Iter`

```
export HeapIndexMap[K, V].Iter(&self): IndexMapIter[K, V]
```

- Flows: The result borrows from self.

An iterator over the entries in insertion order. O(1); a full walk as
IndexMap.Iter's.

### `HeapIndexMap.IterMut`

```
export HeapIndexMap[K, V].IterMut(mut self): IndexMapIterMut[K, V] from self
```

- Flows: The result borrows from self.

A mutable iterator over the entries in insertion order, yielding
`(key: &K, value: mut V)` for each entry once. O(1); a full walk as
IndexMap.Iter's.

### `HeapIndexMap.Len`

```
export HeapIndexMap[K, V].Len(&self): int
```

The number of entries. O(1).

### `HeapIndexMap.New`

```
export HeapIndexMap[K, V].New(a: &Alloc): HeapIndexMap[K, V]
```

- Flows: The result borrows from a.

An empty map on a with the fixed hash of Map.New. O(1), no allocation.
For keys from untrusted input use NewKeyed.

### `HeapIndexMap.NewKeyed`

```
export HeapIndexMap[K, V].NewKeyed(a: &Alloc, key: HashKey): HeapIndexMap[K, V]
```

- Flows: The result borrows from a.

As New, hashing with SipHash-1-3 under key. Use HashKey.New(io) for
untrusted input. The key never changes iteration order. O(1), no allocation.

### `HeapIndexMap.Remove`

```
export HeapIndexMap[K, V].Remove(mut self, k: &K): ?V
```

- Flows: The result borrows what self refers to; self is free after the call.

Removes k and returns its value, or none when k is absent; the other
entries keep their order. The stored key is dropped, so a linear K
panics (code 8). Expected O(1); allocates nothing and frees nothing.

### `HeapIndexMap.Replace`

```
export HeapIndexMap[K, V].Replace(
    mut self,
    a: &Alloc,
    k: K into self,
    v: V into self,
): OutOfMemory!?V
```

- Flows: The result borrows from v. The result borrows what self refers to; self is free after the call.
- Errors: OutOfMemory

Sets k's value to v and returns the old value, or none when k was
absent; k's place is as Set gives it. A present k is released with a, as
Set releases it. OutOfMemory as Set. Expected O(1); growth as Set.

### `HeapIndexMap.Reserve`

```
export HeapIndexMap[K, V].Reserve(mut self, a: &Alloc, n: int): OutOfMemory!void
```

- Errors: OutOfMemory

Makes room for n more new keys as IndexMap.Reserve does, with the
same costs and errors. Only growth checks the allocator (code 12 for
a mismatch). It frees the old arrays on success, the partial arrays
on failure. A pack in place uses no allocator.

### `HeapIndexMap.Set`

```
export HeapIndexMap[K, V].Set(
    mut self,
    a: &Alloc,
    k: K into self,
    v: V into self,
): OutOfMemory!void
```

- Errors: OutOfMemory

Sets k's value to v: a new k goes last, a present one keeps its place,
its stored key stays, and the old value and the given k are released
with a (their Free, or a drop; a linear one that is not Free panics,
code 11). OutOfMemory when the map cannot grow for a new key, and then
the caller still owns k and v. Expected O(1); growth is amortized O(1),
checks that a is the map's allocator, allocates from a and frees the old
arrays.

### `HeapIndexMapEntry`

```
export view struct HeapIndexMapEntry[K: Hash + Eq, V]
```

A lookup in a HeapIndexMap, borrowing the map mutably and the search
key for as long as the entry or a value from it is in use.

### `HeapIndexMapEntry.Found`

```
export HeapIndexMapEntry[K, V].Found(&self): bool
```

Whether this key is present, including after a successful Insert. O(1).

### `HeapIndexMapEntry.Insert`

```
export HeapIndexMapEntry[K, V].Insert(
    mut self,
    a: &Alloc,
    k: K into self,
    v: V into self,
): OutOfMemory!mut V from self
```

- Flows: The result borrows from self.
- Errors: OutOfMemory

Appends k and v and returns the stored value, writable. Panics (code 8)
for a present key or a k unequal to the search key. Both inputs may
be linear. On OutOfMemory the caller keeps both and can retry on the
same entry. One Eq and no new hash, expected amortized O(1). Only
growth checks a (code 12 for a mismatch) and allocates as for Set.

### `HeapIndexMapEntry.Value`

```
export HeapIndexMapEntry[K, V].Value(mut self): ?mut V from self
```

- Flows: The result borrows from self.

The value, writable in place, or none on a miss. O(1), no allocation.

### `HeapPriorityQueue`

```
export linear view struct HeapPriorityQueue[T: Ord]
```

A priority queue backed by an explicit heap Alloc: Pop and Peek give the
least element by T's Ord, and outgrown buffers are freed immediately.
Linear: end it with Free, FreeEmpty or FreeEach.

### `HeapPriorityQueue.Clear`

```
export HeapPriorityQueue[T].Clear(mut self)
```

Removes all elements while keeping the buffer. A queue holding linear
elements panics (code 11) rather than drop them. O(Len()).

### `HeapPriorityQueue.FreeEach`

```
export HeapPriorityQueue[T].FreeEach(self, a: &Alloc, const release: fn(T))
```

Removes every element in heap array order, passes each to release, and
frees the buffer with a. Panics (code 12) when a is not the owner
allocator. O(Len()).

### `HeapPriorityQueue.FreeEmpty`

```
export HeapPriorityQueue[T].FreeEmpty(self, a: &Alloc)
```

Frees the buffer of an empty queue with a. Panics (code 12) when a is not
the owner allocator, or (code 11) when elements remain. O(1).

### `HeapPriorityQueue.Len`

```
export HeapPriorityQueue[T].Len(&self): int
```

The number of elements. O(1).

### `HeapPriorityQueue.New`

```
export HeapPriorityQueue[T].New(a: &Alloc): HeapPriorityQueue[T]
```

- Flows: The result borrows from a.

An empty queue on a. Panics (code 12) on growth or Free with a different
allocator. O(1); allocates nothing until the first Push.

### `HeapPriorityQueue.Peek`

```
export HeapPriorityQueue[T].Peek(&self): ?&T
```

- Flows: The result borrows from self.

The least element, left in place; none when empty. O(1).

### `HeapPriorityQueue.Pop`

```
export HeapPriorityQueue[T].Pop(mut self): ?T
```

- Flows: The result borrows what self refers to; self is free after the call.

The least element, removed; none when empty. Works for linear T. O(log n)
compares and moves; allocates nothing.

### `HeapPriorityQueue.Push`

```
export HeapPriorityQueue[T].Push(mut self, a: &Alloc, x: T into self): OutOfMemory!void
```

- Errors: OutOfMemory

Adds x, growing from a (code 12 if not owner) and freeing any outgrown
buffer immediately. Fails with OutOfMemory without consuming x on
allocation failure. Amortized O(log n) compares.

### `HeapPriorityQueue.SweepWith`

```
export HeapPriorityQueue[T].SweepWith(
    mut self,
    const keep: fn(&T): bool,
    const release: fn(T),
): int
```

Removes the elements keep rejects and returns how many it removed.
Calls keep once per element in heap array order and immediately gives
each rejected value to release, including linear values. O(Len())
comparisons and moves. Keeps the buffer and allocates nothing.

### `HeapSet`

```
export linear view struct HeapSet[T: Hash + Eq]
```

A hash set on an allocator. Add, Has and Remove take expected O(1);
iteration order is unspecified, and depends only on the member type and
the insertions and removals. The members hash with the fixed function
Map.New uses, so whoever picks them can make them collide and each
operation O(n). It remembers its allocator, and an Add, Free, FreeEmpty
or FreeEach with another one panics (code 12). It is linear: give it
back with Free, FreeEmpty or FreeEach. It is Send and Share when T is.

### `HeapSet.Add`

```
export HeapSet[T].Add(mut self, a: &Alloc, x: T into self): OutOfMemory!bool
```

- Errors: OutOfMemory

Adds x and returns true when it was not a member. When it was, the
stored member stays and x is freed with a, with its Free, as
HeapMap.Replace frees a given key; a call is E0701 when T is linear and
not Free. Panics (code 12) when a is not the
allocator given to New. OutOfMemory when the table cannot grow, and then
the caller still owns x and the set is unchanged. Expected O(1); growth
doubles the table and is amortized O(1).

### `HeapSet.Difference`

```
export HeapSet[T].Difference(&self, other: &HeapSet[T]): HeapSetOpIter[T] from self, other
```

- Flows: The result borrows from self and other.

The members of self that are not members of other, in self's order.
Lazy, as Union, walking self only.

### `HeapSet.FreeEach`

```
export HeapSet[T].FreeEach(self, a: &Alloc, const release: fn(T))
```

Hands every member to release, in the set's order, then frees the
table, so the members end as release says rather than with their Free.
Panics (code 12) when a is not the allocator given to New. release may capture
locals and must consume its argument. O(capacity) and n calls of
release.

### `HeapSet.FreeEmpty`

```
export HeapSet[T].FreeEmpty(self, a: &Alloc)
```

Frees the table of an empty set. Panics (code 11) when it holds a
member, and (code 12) when a is not the allocator given to New. O(1).

### `HeapSet.Has`

```
export HeapSet[T].Has(&self, x: &T): bool
```

Whether x is a member. Expected O(1); allocates nothing.

### `HeapSet.Intersection`

```
export HeapSet[T].Intersection(&self, other: &HeapSet[T]): HeapSetOpIter[T] from self, other
```

- Flows: The result borrows from self and other.

The members of self that are members of other, in self's order. Lazy,
as Union, walking self only.

### `HeapSet.IsDisjoint`

```
export HeapSet[T].IsDisjoint(&self, other: &HeapSet[T]): bool
```

Whether self and other share no member. Expected O(min(n, m)): one
lookup per member of the smaller set, stopping at the first shared one.

### `HeapSet.IsSubset`

```
export HeapSet[T].IsSubset(&self, other: &HeapSet[T]): bool
```

Whether every member of self is a member of other. Expected O(n): one
lookup in other per member of self, by its stored hash, stopping at the
first one other lacks; false at once when self has more members.

### `HeapSet.Iter`

```
export HeapSet[T].Iter(&self): HeapSetIter[T]
```

- Flows: The result borrows from self.

Every member, in the set's unspecified order. O(1); a full walk is
O(capacity), and the table never shrinks.

### `HeapSet.Len`

```
export HeapSet[T].Len(&self): int
```

The number of members. O(1).

### `HeapSet.New`

```
export HeapSet[T].New(a: &Alloc): HeapSet[T]
```

- Flows: The result borrows from a.

An empty set on a. O(1); allocates nothing until the first Add.

### `HeapSet.Remove`

```
export HeapSet[T].Remove(mut self, x: &T): bool
```

Removes x and returns whether it was a member. The stored member is
dropped, so a call with a linear T is E0701: Take hands the member back.
Expected O(1); frees nothing.

### `HeapSet.SymmetricDifference`

```
export HeapSet[T].SymmetricDifference(
    &self,
    other: &HeapSet[T],
): HeapSetOpIter[T] from self, other
```

- Flows: The result borrows from self and other.

The members of exactly one of self and other: those of self that other
lacks, then those of other that self lacks. Lazy, as Union.

### `HeapSet.Take`

```
export HeapSet[T].Take(mut self, x: &T): ?T
```

- Flows: The result borrows what self refers to; self is free after the call. The result borrows what x refers to; x is free after the call.

Removes x's member and returns it, a linear one included; none when x
is not a member. Expected O(1); frees nothing.

### `HeapSet.Union`

```
export HeapSet[T].Union(&self, other: &HeapSet[T]): HeapSetOpIter[T] from self, other
```

- Flows: The result borrows from self and other.

The members of self or other, each once: every member of self, then the
members of other that self lacks. Lazy: a full walk takes expected
O(n + m) lookups and the two tables' capacities, and allocates nothing.

### `HeapSetIter`

```
export view struct HeapSetIter[T]
```

The members of a HeapSet in its unspecified order, made by Iter.

### `HeapSetIter.Next`

```
export HeapSetIter[T].Next(mut self): ?&T from self.t
```

- Flows: The result borrows what self.t refers to; self is free after the call.

The next member, or none after the last; allocates nothing. A full walk
is O(capacity).

### `HeapSetOpIter`

```
export view struct HeapSetOpIter[T: Hash + Eq]
```

The members of one of the four operations on two hash sets, made by
Union, Intersection, Difference and SymmetricDifference: those of self
first, in its order, then those of other. Both sets stay borrowed while
it lives.

### `HeapSetOpIter.Next`

```
export HeapSetOpIter[T].Next(mut self): ?&T from self.a, self.b
```

- Flows: The result borrows what self.a refers to; self is free after the call. The result borrows what self.b refers to; self is free after the call.

The next member of the operation, or none after the last; allocates
nothing. Expected O(1) a member it passes, besides the walk over the
tables' slots.

### `HeapSmallList`

```
export linear view struct HeapSmallList[T, const N: int]
```

A heap-backed growable list that stores up to N elements inline inside the
value before spilling to its allocator a, freeing outgrown heap buffers
immediately. Linear: end it with Free, FreeEmpty or FreeEach.

### `HeapSmallList.AsMutSlice`

```
export HeapSmallList[T, N].AsMutSlice(mut self): mut []T from self
```

- Flows: The result borrows from self.

A mutable slice view over all elements. O(1); allocates nothing.

### `HeapSmallList.AsSlice`

```
export HeapSmallList[T, N].AsSlice(&self): []T from self
```

- Flows: The result borrows from self.

A shared slice view over all elements. O(1); allocates nothing.

### `HeapSmallList.Cap`

```
export HeapSmallList[T, N].Cap(&self): int
```

The current capacity (N while inline, or the spilled capacity). O(1).

### `HeapSmallList.Clear`

```
export HeapSmallList[T, N].Clear(mut self)
```

Removes all elements while keeping current storage. A list holding linear
elements panics (code 11) rather than drop them. O(Len()).

### `HeapSmallList.Extend`

```
export HeapSmallList[T, N].Extend(mut self, a: &Alloc, xs: []T): OutOfMemory!void *xs into self
```

- Flows: Stores the loans xs holds in self.
- Errors: OutOfMemory

Appends every element of xs, spilling or growing from a (code 12 if not
owner). Amortized O(xs.Len()).

### `HeapSmallList.FreeEach`

```
export HeapSmallList[T, N].FreeEach(self, a: &Alloc, const release: fn(T))
```

Removes every element in index order, passes each to release, and frees any
spilled heap buffer with a. Panics (code 12) when a is not the owner
allocator. O(Len()).

### `HeapSmallList.FreeEmpty`

```
export HeapSmallList[T, N].FreeEmpty(self, a: &Alloc)
```

Frees any spilled buffer of an empty list with a. Panics (code 12) when a
is not the owner allocator, or (code 11) when elements remain. O(1).

### `HeapSmallList.Get`

```
export HeapSmallList[T, N].Get(&self, i: int): ?&T
```

- Flows: The result borrows from self.

A shared reference to element i, or none when i is out of range. O(1).

### `HeapSmallList.GetMut`

```
export HeapSmallList[T, N].GetMut(mut self, i: int): ?mut T
```

- Flows: The result borrows from self.

A mutable reference to element i, or none when i is out of range. O(1).

### `HeapSmallList.Insert`

```
export HeapSmallList[T, N].Insert(mut self, a: &Alloc, i: int, x: T into self): OutOfMemory!void
```

- Errors: OutOfMemory

Inserts x at index i, shifting elements at i and above right. Panics
(code 2) unless 0 <= i <= Len(), or (code 12) on wrong allocator when
growing. O(Len()).

### `HeapSmallList.IsSpilled`

```
export HeapSmallList[T, N].IsSpilled(&self): bool
```

Reports whether the list has spilled its elements out of inline storage.
O(1).

### `HeapSmallList.Iter`

```
export HeapSmallList[T, N].Iter(&self): SmallListIter[T] from self
```

- Flows: The result borrows from self.

A shared iterator over the elements in index order. O(1); allocates nothing.

### `HeapSmallList.IterMut`

```
export HeapSmallList[T, N].IterMut(mut self): SliceIterMut[T] from self
```

- Flows: The result borrows from self.

A mutable iterator over the elements in index order, yielding each
element once as `mut T`. O(1); allocates nothing.

### `HeapSmallList.Len`

```
export HeapSmallList[T, N].Len(&self): int
```

The number of elements stored. O(1).

### `HeapSmallList.New`

```
export HeapSmallList[T, N].New(a: &Alloc): HeapSmallList[T, N]
```

- Flows: The result borrows from a.

An empty HeapSmallList with inline capacity N that spills into a. Growth or
Free with another allocator panics (code 12). O(1); allocates nothing until
growth passes N.

### `HeapSmallList.Pop`

```
export HeapSmallList[T, N].Pop(mut self): ?T
```

- Flows: The result borrows what self refers to; self is free after the call.

Removes and returns the last element, or none when empty. O(1).

### `HeapSmallList.Push`

```
export HeapSmallList[T, N].Push(mut self, a: &Alloc, x: T into self): OutOfMemory!void
```

- Errors: OutOfMemory

Appends x to the end, spilling or growing from a (code 12 if not owner)
and freeing any outgrown heap buffer immediately. Amortized O(1).

### `HeapSmallList.Remove`

```
export HeapSmallList[T, N].Remove(mut self, i: int): T
```

- Flows: The result borrows what self refers to; self is free after the call.

Removes and returns element i, shifting later elements left. Panics
(code 2) unless 0 <= i < Len(). O(Len()).

### `HeapSmallList.Replace`

```
export HeapSmallList[T, N].Replace(mut self, i: int, x: T into self): T
```

- Flows: The result borrows from x. The result borrows what self refers to; self is free after the call.

Replaces element i with x and returns the old value. Panics (code 2) unless
0 <= i < Len(). Works for linear T. O(1).

### `HeapSmallList.Set`

```
export HeapSmallList[T, N].Set(mut self, i: int, x: T into self)
```

Overwrites element i with x, dropping the prior value. Panics (code 2)
unless 0 <= i < Len(). E0701 when T is linear; use Replace instead. O(1).

### `IndexMap`

```
export view struct IndexMap[K: Hash + Eq, V]
```

A hash map in an arena that iterates in insertion order: Set of a new key
puts it last, Set of a present key keeps its place, and Remove keeps the
order of the rest, so a removed key set again comes last. Lookup takes
expected O(1), O(capacity) in the worst case. For untrusted keys use
NewKeyed. The arena frees the entries unconsumed, so only HeapIndexMap
can hold a linear key or value.

### `IndexMap.Cap`

```
export IndexMap[K, V].Cap(&self): int
```

Capacity in positions, including removed positions until the next
packing or growth. O(1), no allocation.

### `IndexMap.Ensure`

```
export IndexMap[K, V].Ensure(
    mut self,
    k: K into self,
    v: V into self,
): OutOfMemory!mut V from self
```

- Flows: The result borrows from self.
- Errors: OutOfMemory

The value for k, writable, inserting v last first when k is absent. When
k is present the given k and v are dropped. A linear K or V panics (code
8). OutOfMemory as Set. Expected O(1); growth as Set.

### `IndexMap.Entry`

```
export IndexMap[K, V].Entry(mut self, k: &K): IndexMapEntry[K, V] from self, k
```

- Flows: The result borrows from self and k.

Finds k or the place to insert an equal key. One hash and one lookup,
expected O(1), worst O(capacity). Allocates nothing.

### `IndexMap.Get`

```
export IndexMap[K, V].Get(&self, k: &K): ?&V
```

- Flows: The result borrows from self.

The value stored for k, or none. Expected O(1); allocates nothing.

### `IndexMap.GetMut`

```
export IndexMap[K, V].GetMut(mut self, k: &K): ?mut V
```

- Flows: The result borrows from self.

The value stored for k, writable in place, or none. Expected O(1);
allocates nothing.

### `IndexMap.Has`

```
export IndexMap[K, V].Has(&self, k: &K): bool
```

Whether k is present. Expected O(1); allocates nothing.

### `IndexMap.Iter`

```
export IndexMap[K, V].Iter(&self): IndexMapIter[K, V]
```

- Flows: The result borrows from self.

An iterator over the entries in insertion order. O(1); a full walk reads
every position used since the map last packed its array, at most its
capacity, and allocates nothing.

### `IndexMap.IterMut`

```
export IndexMap[K, V].IterMut(mut self): IndexMapIterMut[K, V] from self
```

- Flows: The result borrows from self.

A mutable iterator over the entries in insertion order, yielding
`(key: &K, value: mut V)` for each entry once. O(1); a full walk as
Iter's.

### `IndexMap.Len`

```
export IndexMap[K, V].Len(&self): int
```

The number of entries. O(1).

### `IndexMap.New`

```
export IndexMap[K, V].New(a: &Arena): IndexMap[K, V]
```

- Flows: The result borrows from a.

An empty map in a with the fixed hash of Map.New. O(1), no allocation.
For keys from untrusted input use NewKeyed.

### `IndexMap.NewKeyed`

```
export IndexMap[K, V].NewKeyed(a: &Arena, key: HashKey): IndexMap[K, V]
```

- Flows: The result borrows from a.

As New, hashing with SipHash-1-3 under key. Use HashKey.New(io) for
untrusted input. The key never changes iteration order. O(1), no allocation.

### `IndexMap.Remove`

```
export IndexMap[K, V].Remove(mut self, k: &K): ?V
```

- Flows: The result borrows what self refers to; self is free after the call.

Removes k and returns its value, or none when k is absent; the other
entries keep their order. The stored key is dropped. Expected O(1);
allocates nothing and frees nothing.

### `IndexMap.Replace`

```
export IndexMap[K, V].Replace(mut self, k: K into self, v: V into self): OutOfMemory!?V
```

- Flows: The result borrows from v. The result borrows what self refers to; self is free after the call.
- Errors: OutOfMemory

Sets k's value to v and returns the old one, or none when k was absent;
k's place is as Set gives it, and a present k is dropped. A linear K or V
panics (code 8). OutOfMemory as Set. Expected O(1); growth as Set.

### `IndexMap.Reserve`

```
export IndexMap[K, V].Reserve(mut self, n: int): OutOfMemory!void
```

- Errors: OutOfMemory

Makes room for n more new keys without further growth. Panics (code 2)
for negative n. OutOfMemory if Len() + n exceeds 2^30 or the arena
cannot grow the map. Failure leaves the map unchanged. O(1) with room,
else a pack in place or new arena arrays and an index rebuild from
stored hashes, expected O(capacity).

### `IndexMap.Set`

```
export IndexMap[K, V].Set(mut self, k: K into self, v: V into self): OutOfMemory!void
```

- Errors: OutOfMemory

Sets k's value to v: a new k goes last, a present one keeps its place,
its stored key stays, and the given k and the old value are dropped. A
linear K or V panics (code 8). OutOfMemory when the arena cannot grow the
map for a new key, and then the caller still owns k and v. Expected
O(1); growth is amortized O(1), allocates from the arena and leaves the
old arrays to it.

### `IndexMapEntry`

```
export view struct IndexMapEntry[K: Hash + Eq, V]
```

A lookup in an IndexMap. The entry borrows the map mutably and the
search key until the entry and any values borrowed from it expire.

### `IndexMapEntry.Found`

```
export IndexMapEntry[K, V].Found(&self): bool
```

Whether this key is present, including after a successful Insert. O(1).

### `IndexMapEntry.Insert`

```
export IndexMapEntry[K, V].Insert(
    mut self,
    k: K into self,
    v: V into self,
): OutOfMemory!mut V from self
```

- Flows: The result borrows from self.
- Errors: OutOfMemory

Appends k and v and returns the stored value, writable. Panics for
a present key or a k unequal to the search key. A linear key or
value is E0701. On OutOfMemory the caller keeps both inputs and can
retry on the same entry. One Eq and no new hash, expected amortized
O(1) with packing and arena growth as for Set.

### `IndexMapEntry.Value`

```
export IndexMapEntry[K, V].Value(mut self): ?mut V from self
```

- Flows: The result borrows from self.

The value, writable in place, or none on a miss. O(1), no allocation.

### `IndexMapIter`

```
export view struct IndexMapIter[K, V]
```

The entries of an IndexMap or HeapIndexMap in insertion order. The map
stays borrowed while the iterator lives.

### `IndexMapIter.Next`

```
export IndexMapIter[K, V].Next(mut self): ?(key: &K, value: &V) from self.t
```

- Flows: The result borrows what self.t refers to; self is free after the call.

The next entry in insertion order, or none after the last; allocates
nothing. A step skips the removed positions before the next entry.

### `IndexMapIterMut`

```
export view struct IndexMapIterMut[K, V]
```

The entries of an IndexMap or HeapIndexMap in insertion order, each key
as `&K` and each value once as `mut V`.

### `IndexMapIterMut.Next`

```
export IndexMapIterMut[K, V].Next(mut self): ?(key: &K, value: mut V) from self.slots
```

- Flows: The result borrows what self.slots refers to; self is free after the call.

The next entry in insertion order with a mutable value, or none after
the last; allocates nothing. A step skips the removed positions before
the next entry.

### `NextSetBit`

```
export NextSetBit(words: []u64, bits: int, start: int): ?int
```

The first set bit in start..bits, or none if the range is empty or
all clear. Bit 0 is the low bit of words[0]. Ignores padding and spare
words. Panics (code 2) if start or bits is negative or words is too
short for bits. O(words scanned). Allocates nothing.

### `PriorityQueue`

```
export view struct PriorityQueue[T: Ord]
```

A priority queue in an arena: Pop and Peek give the least element by
T's Ord. Push and Pop are O(log n), Peek O(1). Equal elements come out
in no stated order. Its storage is freed with the arena, its elements
unconsumed, so it holds no linear value: Push of one is E0701.

### `PriorityQueue.Clear`

```
export PriorityQueue[T].Clear(mut self)
```

Removes all elements while keeping the buffer. O(Len()).

### `PriorityQueue.Len`

```
export PriorityQueue[T].Len(&self): int
```

The number of elements. O(1).

### `PriorityQueue.New`

```
export PriorityQueue[T].New(a: &Arena): PriorityQueue[T]
```

- Flows: The result borrows from a.

An empty queue in a. O(1); allocates nothing until the first Push.

### `PriorityQueue.Peek`

```
export PriorityQueue[T].Peek(&self): ?&T
```

- Flows: The result borrows from self.

The least element, left in place; none when empty. O(1).

### `PriorityQueue.Pop`

```
export PriorityQueue[T].Pop(mut self): ?T
```

- Flows: The result borrows what self refers to; self is free after the call.

The least element, removed; none when empty. O(log n) compares and
moves; allocates nothing.

### `PriorityQueue.Push`

```
export PriorityQueue[T].Push(mut self, x: T into self): OutOfMemory!void
```

- Errors: OutOfMemory

Adds x. Fails with OutOfMemory when the queue is full and the arena
cannot grow it; the queue grows before it takes x, so x is consumed
only on success. O(log n) compares, amortized; a growth allocates from
the arena and leaves the old array to it. T may not be linear (E0701 at
the call).

### `PriorityQueue.Sweep`

```
export PriorityQueue[T].Sweep(mut self, const keep: fn(&T): bool): int
```

Removes the elements keep rejects and returns how many it removed.
Calls keep once per element in heap array order. O(Len()) comparisons
and moves. Keeps the buffer and allocates nothing.

### `SmallList`

```
export view struct SmallList[T, const N: int]
```

An arena-backed growable list that stores up to N elements inline inside
the value before spilling to its arena. Moves bitwise when not spilled.
T may not be linear (E0701 on Push, Insert, Set and Extend): use
HeapSmallList for linear values.

### `SmallList.AsMutSlice`

```
export SmallList[T, N].AsMutSlice(mut self): mut []T from self
```

- Flows: The result borrows from self.

A mutable slice view over all elements. O(1); allocates nothing.

### `SmallList.AsSlice`

```
export SmallList[T, N].AsSlice(&self): []T from self
```

- Flows: The result borrows from self.

A shared slice view over all elements. O(1); allocates nothing.

### `SmallList.Cap`

```
export SmallList[T, N].Cap(&self): int
```

The current capacity (N while inline, or the spilled capacity). O(1).

### `SmallList.Clear`

```
export SmallList[T, N].Clear(mut self)
```

Removes all elements while keeping current storage (inline or spilled).
O(Len()).

### `SmallList.Extend`

```
export SmallList[T, N].Extend(mut self, xs: []T): OutOfMemory!void *xs into self
```

- Flows: Stores the loans xs holds in self.
- Errors: OutOfMemory

Appends every element of xs, spilling to the arena when needed. T may not
be linear (E0701 at the call). Amortized O(xs.Len()).

### `SmallList.Get`

```
export SmallList[T, N].Get(&self, i: int): ?&T
```

- Flows: The result borrows from self.

A shared reference to element i, or none when i is out of range. O(1).

### `SmallList.GetMut`

```
export SmallList[T, N].GetMut(mut self, i: int): ?mut T
```

- Flows: The result borrows from self.

A mutable reference to element i, or none when i is out of range. O(1).

### `SmallList.Insert`

```
export SmallList[T, N].Insert(mut self, i: int, x: T into self): OutOfMemory!void
```

- Errors: OutOfMemory

Inserts x at index i, shifting elements at i and above right. Panics
(code 2) unless 0 <= i <= Len(). T may not be linear (E0701 at the call).
O(Len()).

### `SmallList.IsSpilled`

```
export SmallList[T, N].IsSpilled(&self): bool
```

Reports whether the list has spilled its elements out of inline storage.
O(1).

### `SmallList.Iter`

```
export SmallList[T, N].Iter(&self): SmallListIter[T] from self
```

- Flows: The result borrows from self.

A shared iterator over the elements in index order. O(1); allocates nothing.

### `SmallList.IterMut`

```
export SmallList[T, N].IterMut(mut self): SliceIterMut[T] from self
```

- Flows: The result borrows from self.

A mutable iterator over the elements in index order, yielding each
element once as `mut T`. O(1); allocates nothing.

### `SmallList.Len`

```
export SmallList[T, N].Len(&self): int
```

The number of elements stored. O(1).

### `SmallList.New`

```
export SmallList[T, N].New(a: &Arena): SmallList[T, N]
```

- Flows: The result borrows from a.

An empty SmallList with inline capacity N that spills into a. O(1);
allocates nothing until growth passes N.

### `SmallList.Pop`

```
export SmallList[T, N].Pop(mut self): ?T
```

- Flows: The result borrows what self refers to; self is free after the call.

Removes and returns the last element, or none when empty. O(1).

### `SmallList.Push`

```
export SmallList[T, N].Push(mut self, x: T into self): OutOfMemory!void
```

- Errors: OutOfMemory

Appends x to the end, spilling inline elements to the arena when growth
passes N. T may not be linear (E0701 at the call). Amortized O(1).

### `SmallList.Remove`

```
export SmallList[T, N].Remove(mut self, i: int): T
```

- Flows: The result borrows what self refers to; self is free after the call.

Removes and returns element i, shifting later elements left. Panics
(code 2) unless 0 <= i < Len(). O(Len()).

### `SmallList.Set`

```
export SmallList[T, N].Set(mut self, i: int, x: T into self)
```

Overwrites element i with x. Panics (code 2) unless 0 <= i < Len().
T may not be linear (E0701 at the call). O(1).

### `SmallListIter`

```
export view struct SmallListIter[T]
```

A shared iterator over the elements of a SmallList or HeapSmallList in
index order; made by Iter.

### `SmallListIter.Next`

```
export SmallListIter[T].Next(mut self): ?&T from self.xs
```

- Flows: The result borrows what self.xs refers to; self is free after the call.

The next element reference, or none after the last. O(1); allocates
nothing.

<!-- api:end -->
