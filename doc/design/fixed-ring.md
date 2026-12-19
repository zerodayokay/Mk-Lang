# Fixed storage for serial input and chat history

Use one [`FixedRing[T, N]`](../std/coll.md#bounded-input-and-history) for both full-queue policies. Keep the synchronization, drop counter and logging policy in the callers. A separate queue type would duplicate the same layout, indexing and removal operations.

- [Serial input](../../Dogfoods/kernel/src/arch/input_queue.mk) owns 512 bytes inside a static spin lock. An interrupt can deliver input before heap setup. `TryPush` returns a rejected byte and preserves the older bytes.
- [Chat](../../Dogfoods/chat/src/hub/history.mk) owns two 64-entry windows. `Overwrite` returns the oldest entry at saturation. Chat discards this plain value. A snapshot under the pending lock must remain valid as soon as senders reuse the slots. Copying the inline ring gives the writer its own array.

## Alternatives

The [test wrapper](../../std/coll/tests_fixedring.mk) reserves a `Deque` once. It checks the requested limit before each push because `Cap()` can round up. On overflow it either returns the input or pops the front before pushing. It never grows after construction. This is a good fit for run-time bounds when an arena is already available.

The wrapper can use caller memory via `mem.Fixed` and `Arena.NewIn`. That still needs an arena, a fallible reservation and a live loan. A deque is a unique view, so a plain chat snapshot would need a separate copy of its contents. The kernel would need to initialize the backing storage and keep its allocator alive. The inline form needs neither setup step. Both callers previously kept their own inline arrays. They retain the same storage layout in bytes.

Only `Plain` elements qualify. Supplying initialized slots makes even `str` usable without synthesizing an invalid zero value. No slot owns a resource that requires release. For such resources, bound a `HeapDeque` in the caller and return or release the displaced element. The [guide](../std/coll.md#bounded-input-and-history) covers the borrow rules and the bytes left behind by `Clear`.

## Storage and work

The following are deterministic counts from Mk 0.14.1 at `e1ee7112a` with this change, on Windows 11 Pro x86-64, Ryzen 7 9800X3D and LLVM 21.1.8. The named tests below use `SizeOf` for values, `mem.Failing` for allocation and growing resize requests, and `mem.Counting` for peak live bytes requested by a fresh arena. The wrapper itself is 48 bytes. The arena peak includes its slots and chunk overhead. A shared arena could already have room for those slots.

| Workload | Inline ring | Deque slots | Arena peak | Arena requests | Work after construction |
|---|---:|---:|---:|---:|---|
| Chat, 64 entries of 272 bytes | 17,424 B | 17,408 B | 21,520 B | 2 | 193 appends, 129 displacements, 64 retained |
| Serial input, 512 bytes | 528 B | 512 B | 4,096 B | 1 | 789 arrivals, 20 rejected, 769 removals |

The history workload uses an entry of the same size and alignment as chat's `Entry` and checks every displaced sequence number. The chat test measures the actual type and checks delivery through both windows. The input test exercises the kernel's own admission code. Neither implementation grew. The ring takes no allocator. The wrapper returned all its arena chunks, including after one-shot and persistent refusal. The tests also run the wrapper from caller buffers of 24,576 and 4,103 bytes, including room for alignment.

At saturation the wrapper removes one front value and appends one value for each overwrite. The inline ring replaces the front slot and advances the head. A rejection writes no slot. A separate shifting array checks both implementations after 512 operations at each capacity 0, 1, 3, 4, 7 and 8, including both contiguous runs and every index.

Chat's `History` occupies 34,896 bytes. Each nonempty flush takes one 17,424-byte snapshot. Empty flushes and individual records copy no whole ring. In the release build's LLVM pack containing `History:Flush`, running `opt -passes='default<O3>' -S` on the IR saved by `mk build --release --emit-ll` showed one whole-ring copy. The original body had two whole-ring transfers plus calls to construct and store the empty replacement. These counts describe that optimized pack before linking. They give no elapsed-time estimate.

## Reproduce

Run from the repository root with a compiler built from the checkout, or with `MK_STD` pointing to its `std` directory.

```sh
mk test --strict --show-output --run "FixedRing" --std std.coll
mk test --strict --show-output --run "History.Flush" Dogfoods/chat
mk test --strict --run "serial input preserves" Dogfoods/kernel/src/arch/input_queue.mk
mk corpus --strict --only "doc/std/coll.md:*"
mk build --target x86_64-freestanding -o "$OUT" Dogfoods/kernel
```

Set `OUT` to a build directory outside the checkout. The kernel build checks linking. Boot and UART delivery require [QEMU](../../Dogfoods/kernel/README.md#tests).
