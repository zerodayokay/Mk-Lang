# Testing ordered maps as a client

Run these commands at the repository root with a freshly built `mk` on PATH.

```sh
mk test --strict --show-output --run indexmap_history tests/stdlib
go test -p 2 -run '^TestFuzzSeeds_IndexMapHistory$' ./std
go run ./tools/gate lock -- mk test --strict --show-output --fuzz fuzz_indexmap_history --fuzztime 15s tests/stdlib
```

The first command checks saved histories and runs the allocation tests. The Go test requires one `fuzz input` line per corpus file in name order, ignoring `.report` files. The last command mutates histories under the machine lock. Keep a reproducer under [the target's corpus](testdata/fuzz/fuzz_indexmap_history) and replay it with the first command.

## Histories

Each callback checks the empty maps, then at most 256 operations. The low four bits of the first byte select the zero-based heap allocation or growing resize to refuse if reached. Bit 4 selects keyed hashing. In each following byte, the low five bits are a key and the high three select an operation.

| High bits | Operation |
|---|---|
| 0 | Update or insert through Entry and check its value |
| 1 | Ensure, check the initial value and increment it |
| 2 | Replace and check the returned value |
| 3, 7 | Remove and check the returned value |
| 4 | Set |
| 5 | Increment through GetMut if present |
| 6 | Increment each value by its one-based position through IterMut |

The inserted value starts at the operation's one-based position in the history. A fixed array tracks insertion order independently of the maps. After every operation the test compares both maps' lengths, iteration order and lookups with the model. It checks that hits, removals and in-place edits make no growing request on the heap map. A refused insert must preserve the contents, heap block count and requested live bytes. The same operation is then retried.

## Exhausting the allocator

The separate deterministic test counts requests on a successful run, then refuses each in turn with `mem.Failing.New` and again with `NewFrom`. A transient refusal must let the retry succeed. A persistent one must leave the same prefix intact after both attempts.

The heap case retries with the same colliding linear keys and linear values. It consumes the refused pair if both attempts fail and checks every retained pair on release with `FreeEach`. The arena case includes creation and chunk growth. An arena can keep partial storage until `Free`, so this test checks the logical map on each failure and checks live allocations and bytes after cleanup. Both cases use `mem.Counting` over the caller's heap.

The keyed map repeats this matrix for both `Entry.Insert` and `Reserve(1)` before every insertion. A miss retries the same entry, a hit makes no request, and an insertion after a reservation must also make no request. The saved `entry-retry` case removes and reinserts keys across packing, then refuses growth.

`mk test --cover` measures this client package. It does not instrument the compiler's embedded standard library.
