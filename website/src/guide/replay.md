---
description: Find an ordering bug in two Mk tasks, replay the failing schedule with std.sim, and verify the fix against every schedule in a bounded search.
---

# Replay a failing schedule

Two tasks send an event each. The lower event number has priority, so the consumer should choose event `1` every time. What happens if event `2` arrives first?

You can answer that question with one file and [an installed compiler](./installation). You'll run a passing test, make it fail by changing only the order of execution, then keep the failing schedule while you fix the code.

## Run the test once

Save this as `race.mk`. Both tasks use the simulated `Io` from [`std.sim`](/reference/std/sim). The seed is `1`.

```mk
// verdict: ok
// Two events compete. A single consumer decides which event wins.
import std.sim

Emit(io: Io, ch: &Chan[int], event: int) {
    io.Yield() else { return }
    ch.Send(io, event) else {}
}

Race(a: &Arena, seed: u64): OutOfMemory!int {
    var world := try sim.Sim.New(a, seed)
    onerr world.Free()
    io := world.Io()
    alloc := world.Arena().Alloc()
    ch := try Chan[int].New(alloc, 2)
    scope sc := io.Scope() {
        sc.go Emit(io, &ch, 1)
        sc.go Emit(io, &ch, 2)
    }
    first := ch.Recv(io).Must()
    second := ch.Recv(io).Must()
    Assert(first != second)
    ch.Free(alloc)
    world.Free()
    return first
}

test "winner" (sys: &System) {
    Assert(Race(sys.arena, 1).Must() == 1)
}
```

```sh
mk test --run winner race.mk
```

```text
PASS main "winner"
1 passed, 0 failed
```

The [scope](./concurrency#tasks-in-scopes) waits for both senders to finish. The channel has room for both events, so neither sender needs to wait for the consumer. Each `Yield` gives the scheduler another chance to choose a task.

The channel protects its contents, but it makes no promise about which task sends first. The test has checked just one order.

## Explore other orders

Keep the file unchanged. Ask the test runner to try up to 16 schedules, varying the first four decisions where more than one simulated task is ready.

```sh
mk test --run winner --explore-schedules 16 --explore-depth 4 race.mk
```

**Expect this command to fail.** On the second schedule the assertion in `winner` fails. The report includes `--explore-depth 4 --replay-schedule 0,0,1`. The runner stops at the failure and tries to simplify the choices while preserving the failure and its output.

| Choice | What the scheduler does |
|---|---|
| First `0` | Run the task the seed would have picked |
| Second `0` | Keep the seeded choice again |
| `1` | Run the first other ready task |

Each position in the list corresponds to one scheduling decision. A step with only one runnable task consumes no choice. After the specified choices, the seeded scheduler takes over.

## Reproduce the failure

Copy the choices from the report. Keep the same seed, test inputs and depth. Quotes keep the comma-separated choices together in a shell.

```sh
mk test --run winner --explore-depth 4 --replay-schedule "0,0,1" race.mk
```

This time the test fails in **one run**. Look at the two assertions. The first accepted two distinct values. The second rejected the winner. Since exactly one task sends each number, you know that `Recv` returned `2` and then `1`.

## Choose by priority

Both events are already available. Compare them before returning. In `Race`, replace only `return first` with this line. Keep the test unchanged.

```diff
-    return first
+    return if first < second { first } else { second }
```

Run the exact failing order first, then repeat the search.

```sh
mk test --run winner --explore-depth 4 --replay-schedule "0,0,1" race.mk
mk test --run winner --explore-schedules 16 --explore-depth 4 --json race.mk
```

The replay passes. In the JSON report, `tests[0].schedule` records what the second command covered.

| Field | Value | Meaning |
|---|---|---|
| `runs` | `6` | The runner used six of the 16 allowed schedules |
| `max_choices` | `3` | At most three decisions had competing tasks |
| `exhausted` | `true` | The runner finished the search within the chosen depth |

The bound matters. A larger program may have choices beyond that depth. The reason this fix works for either arrival order is simpler than the search. Both `(1, 2)` and `(2, 1)` produce the same minimum.

## Apply it to your tests

Pass the simulated `Io` through to every wait. Each run starts a new test process, and native file writes or network calls can happen again. Isolate those effects before exploring. Save the test revision, seed, inputs, depth and replay choices together when reporting a failure.

For a failure involving the disk or network, see [testing crash safety](/examples/cookbook#test-crash-safety-under-simulation). The [runner reference](/tools/#9-simulation-record-and-replay) explains fault reduction, replay masks and the limits of native I/O counts. The [agent workflow](./agent-workflow) shows how to check a change from structured compiler reports.
