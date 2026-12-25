---
description: test blocks beside the code, mk test running each test in its own process, contracts with requires, ensures and invariant, property testing, fuzzing, benchmarks and deterministic simulation.
---

# Testing and contracts

## Tests

Write a named `test` block beside the code it checks. `mk test` runs each test in its own process so a panic in one test leaves the rest free to run. Save this example as `clamp.mk`.

```mk
// verdict: ok
Clamp(x: int, lo: int, hi: int): int
    requires lo <= hi
    ensures result >= lo && result <= hi
{
    if x < lo { return lo }
    if x > hi { return hi }
    return x
}

test "clamp keeps a value inside the range" {
    Assert(Clamp(5, 0, 3) == 3)
    Assert(Clamp(-1, 0, 3) == 0)
}

test "a list on the heap" (sys: &System) {
    a := sys.heap.Alloc()
    var xs := HeapList[int].New(a)
    defer xs.Free(a)
    try xs.Push(a, 4)
    Assert(xs.Len() == 1)
}
```

```text
$ mk test clamp.mk
PASS main "clamp keeps a value inside the range"
PASS main "a list on the heap"
2 passed, 0 failed
```

- `Assert(cond)` panics when `cond` is false, which fails the test. The report shows both sides of a comparison, so write `Assert(got == want)`. To check for an error, write `Assert(F() is err(NotFound))`.
- `testing.ExpectPanic(want)` lets a test assert that code panics with a message containing `want`, and `testing.LiveHeap()` reports live heap blocks and bytes.
- A test may take `(sys: &System)` to get memory and I/O. It may use `try`: an error fails it.
- A test's heap reports leaks. Pass `--show-output` to `mk test` to print passing tests' output too.

## Contracts

`requires`, `ensures` and a struct's `invariant` are contracts:

- `requires` states what the caller must pass; `ensures` states what the function returns, with `result` naming the return value.
- They are checked in development and test builds and under `--profile checked`, and left out of release builds.
- A false contract panics with the message `contract`.

Contracts document a function in a form the compiler checks, and they drive the property tester.

## Property testing

Run `mk test --prop` to generate inputs from the function's parameter types and check its contracts. This runs separately from the example tests. If an input breaks a contract, the property tester tries to shrink the failure to a small, reproducible call.

```text
$ mk test --prop clamp.mk
PASS main "prop Clamp"
    111 cases, 88 discarded by requires or invariant
1 passed, 0 failed (prop seed 30798615365709680)
```

The tester discards inputs where `lo > hi`, since those violate the caller's obligation. For the rest, it checks the result against both bounds. Repeat this run with `mk test --prop --sim 30798615365709680 clamp.mk`. See [contracts and the property tester](/tools/#7-contracts-and-the-property-tester) for how Mk keeps failing cases.

## Fuzzing and benchmarks

[`std.testing`](/reference/std/testing) registers fuzz targets and benchmarks from `test` blocks. `mk bench` runs the benchmarks and prints their statistics.

## Deterministic simulation

Use [`std.sim`](/reference/std/sim) to give a test control over its clock, disk, network and task scheduling. Pass the simulated `Io` anywhere the application would use `sys.io`. With the same inputs and seed, the simulated scheduler makes the same choices.

| What you want to test | Where to start |
|---|---|
| A different task wins a race | [Explore and replay competing sends](./replay) |
| A crash interrupts an update | [Simulate a disk failure](/examples/cookbook#test-crash-safety-under-simulation) |
| A real run's I/O calls must complete in the same order | [Record and replay concurrent I/O](/reference/std/sim#recording-and-replay) |

## Filter test reports

For the file above, `mk test --run clamp --json clamp.mk` selects tests with `clamp` in the name. Verify that the expected name appears in `tests` before relying on the pass count. See the [agent workflow](./agent-workflow#verify-the-result) for a complete example.

## Next

[Compile-time code](./compile-time).
