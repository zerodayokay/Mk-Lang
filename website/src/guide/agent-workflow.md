---
description: Use Mk's JSON diagnostics and compiler queries to repair an order calculator, check its effects, and trace generated code and generic instances.
---

# Agent workflow

A small order calculator fails to compile. Your task is to repair it, check that pricing neither allocates nor suspends, and verify both order sizes. The same commands work in a terminal and in a coding agent that reads JSON and process exit statuses.

## Start with a failing file

Save this as `order.mk` in an empty directory. The small order contains the first two items. Passing `--extra` includes all four. There's one deliberate error in `Price`.

```mk
// verdict: reject E0404
import std.cli

struct Flags {
    /// Include the extra items.
    export extra: bool
}

gen cli.Args(Flags)

Pick[T: Plain](extra: bool, small: T, large: T): T {
    if extra {
        return large
    }
    return small
}

Price(items: []int): int {
    total := 0
    for item in items {
        total += item // <- E0404
    }
    return total
}

export Main(sys: &System): cli.Error|WriteError!void {
    flags := try Flags.Parse(sys.arena, sys.args[1..])
    n := Pick(flags.extra, 2, 4)
    label := Pick(flags.extra, "small", "large")
    items := [2, 3, 5, 7]
    try sys.Print("{label} {cost}\n", (label, cost: Price(items[..n])))
}

test "price" {
    Assert(Price(&[]) == 0)
    Assert(Price(&[2, 3]) == 5)
}
```

## Locate the cause

Run these commands separately. The check returns status `1` and writes a [diagnostic report](/tools/#3-diagnostics) to standard output.

```sh
mk check --json order.mk
mk explain --json E0404
```

The report has `version: 1`, `phase: "flow"` and `omitted: 0`. Read the first entry in `diagnostics`.

| Field | Value in this file | How to use it |
|---|---|---|
| `code` | `E0404` | Look up the [assignment rule](/reference/errors#e0404) |
| `root` | `1` | The first diagnostic is its own cause. Group other entries with this root before editing |
| `at` | Line 20, column 9 | The loop tries to change `total` here |
| `facts.declared_at` | `order.mk:18:5` | This is the declaration that needs changing |
| `fixes[0].class` | `proven` | Mk can apply the edit and recheck it |

Diagnostic positions start at one. Columns count bytes. If several errors share a root, fix that cause first and run the check again. A clean phase can uncover errors in the next one.

## Review and apply the repair

```sh
mk fix --dry-run order.mk
```

The dry run reports one round and ends with `stopped: clean`. The file is still unchanged. The proposed edit makes `total` mutable.

```diff
-    total := 0
+    var total := 0
```

`mk fix` applies only [proven fixes](/tools/#4-fix-classes). A suggestion marked `compiles` can change behavior, so choosing it requires understanding the program. Here you can apply the proven edit, format the file and check every reachable generic instance without linking.

```sh
mk fix order.mk
mk fmt order.mk
mk check --instances --json order.mk
```

```json
{"version":1,"phase":null,"diagnostics":[],"omitted":0}
```

## Check the pricing policy

Start with the signature, then look at what the body and its direct calls can do. `--root` tells each query which program to check.

```sh
mk query sig Price --root order.mk --json
mk query effects Price --root order.mk --json
mk query effects Price --require "nosuspend,noalloc" --root order.mk --json
```

The signature is `Price(items: []int): int`. In `effects.facts`, both `suspend` and `alloc` have status `absent`. The last command exits `0`. Use that exit status in automation. Without `--require`, the query can report a possible effect and still succeed.

Try a stricter policy on its own. This command **should exit 1**.

```sh
mk query effects Price --require nopanic --root order.mk --json
```

The report includes this entry in `effects.facts`.

```json
{"name":"panic","status":"possible","witness":"Price checked operation"}
```

The addition in `Price` can overflow for other inputs. Small test values don't establish a guarantee for every slice. A required effect that remains unknown also fails the check. Keep the witness and any unresolved calls with the result. If callers must always be able to rely on a guarantee, [declare it on the function](./functions#effect-guarantees).

## Review a public signature

Suppose the next change will make `Price` available to other modules. These queries show what the private function does today and what an exported declaration would say, without changing your file.

```sh
mk query facts Price --root order.mk --json
mk query publish Price --root order.mk --json
```

`facts.flow.edges` is empty. The function reads a borrowed slice and returns an independent integer. The proposed signature is `export Price(items: []int): int`.

Look at the difference between `facts.effects` and `effects.facts` in the first report. The first list is empty because `Price` declares no guarantees. The second contains what the compiler established from its body. Decide which guarantees to maintain for callers before exporting.

## Trace a build decision

Choose the query that answers the question at hand. Each of these runs on the repaired file.

### Which modules did the checker reuse?

```sh
mk query cache --root order.mk --json
```

Find `module: "main"` in `cache`. On a warm check you can see `decision: "reused"` and `reason: "inputs and dependency reads match"`. On a miss, read the reason before changing the cache. These entries describe module interfaces.

### Which versions of Pick reach the binary? {#instances}

```sh
mk query instances Pick --root order.mk --json
```

This query builds in a temporary directory. Find `main.Pick[int]` and `main.Pick[str]` by `name` in `instances`. The first picks a count and the second picks a label. Keep the reported target and profile when comparing builds. An unreachable function has no instance.

### Where is Flags.Parse defined? {#parser-origin}

```sh
mk explain-gen Flags.Parse --root order.mk --json
```

Read `comptime.generated`. The `generator` is `std.cli.Args`, and `invocation` points to `order.mk:8:1`. To add an option, change the fields of `Flags`. The generated parser will follow. The [generator guide](./compile-time#generators) covers other uses.

## Verify the result

```sh
mk test --run price --json order.mk
mk run order.mk
mk run order.mk -- --extra
```

Check that the named test actually ran. Look for a test named `price` with `result: "pass"` and report totals of `passed: 1` and `failed: 0`. The two program runs produce these lines in order.

```text
small 5
large 17
```

A useful change report can now say what changed, which checks passed and which guarantee remains out of scope. Here, making `total` mutable fixed E0404. The test and both CLI paths passed. `Price` satisfies `nosuspend,noalloc`, and checked arithmetic can still panic.

## Further checks

- Before exporting a function, use [borrow and effect queries](/tools/#54-borrow-and-effect-queries) to review inferred flows, error paths and the proposed public signature.
- For an intermittent failure, [replay a failing schedule](./replay) and record the seed and choices with your report.
- For familiar-looking code that fails in Mk, see [common mistakes from Rust, Go and Zig](./agents).
