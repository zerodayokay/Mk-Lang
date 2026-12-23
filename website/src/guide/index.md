---
description: Run a short Mk program and its test, then choose a path through ownership, error handling, concurrency and compiler queries.
---

# What is Mk?

Mk is a compiled language for memory-safe systems programming on both CPUs and GPUs without a garbage collector. You decide where data lives and when to release it. The compiler checks that callers respect those decisions, across concurrent tasks and native GPU shaders.

## Choose a starting point

| I want to… | Start here |
|---|---|
| Run my first file | [Install Mk](./installation) and follow the [quick start](./quick-start) |
| Build a command-line tool | [Count and rank words in a file](./first-program) |
| Understand a borrowed value | [Follow a loan from an arena to its last use](./memory) |
| Reproduce an intermittent test failure | [Explore and replay task schedules](./replay) |
| Write native GPU shaders | [Compute, graphics and ray queries in Mk](./gpu) |
| Work with a coding agent | [Read diagnostics, repair code and check effects](./agent-workflow) |
| Translate a familiar idiom | [Compare syntax](/reference/language/habits-from-other-languages) or [look up common mistakes](./agents) |

## Read one program

Save this as `words.mk`. It counts words in a string. The test beside the function covers empty input and repeated spaces.

```mk
// verdict: ok
CountWords(text: str): int {
    var count := 0
    for _ in text.Words() {
        count += 1
    }
    return count
}

test "count words" {
    Assert(CountWords("") == 0)
    Assert(CountWords("one  two") == 2)
}

export Main(sys: &System): WriteError!void {
    n := CountWords("one  two three")
    try sys.Print("{n} words\n", (n))
}
```

```text
$ mk run words.mk
3 words
```

`export Main` starts the program. `sys` gives it access to the process's arguments, memory and I/O. `CountWords` only needs a read-only view of the text. It uses `var` for the count because that value changes on every iteration.

Printing can fail. `WriteError!void` says the call can return a write error or finish with no value. `try` passes an error up to the caller. An error that reaches the top of `Main` is printed and the program exits with status 1.

Run the test separately, then ask the compiler for the function's signature.

```sh
mk test --run "count words" words.mk
mk query sig CountWords --root words.mk
```

```text
PASS main "count words"
1 passed, 0 failed
CountWords(text: str): int
module main
```

[Your first program](./first-program) takes this idea further. It reads text from disk, counts each distinct word in a map and sorts the results.

## What the compiler checks

- **Ownership.** A reference must stay within the lifetime of the storage it borrows. [Arenas](./memory#arenas) can release many values at once. A [linear value](./memory#plain-unique-and-linear-values), such as a file or lock guard, must be consumed exactly once on each path.
- **Errors.** A function declares the errors it can return. A caller must handle each failure or [propagate it](./errors).
- **Effects.** A callback can promise to avoid actions such as allocating or suspending. The compiler checks [these guarantees](./functions#effect-guarantees) through calls and cleanup paths.
- **Sharing.** Tasks can borrow their parent's locals. The compiler rejects conflicting writes, and [scopes](./concurrency#tasks-in-scopes) wait for all their tasks to finish.

Generated code checks array bounds, division by zero and integer overflow even in a release build. Use a [wrapping operator](./operators) such as `+%` when overflow is part of the calculation.

## Continue through the guide

Start with [syntax](./syntax), [variables](./variables) and [types](./types). Then try [strings](./strings), [collections](./collections) and [control flow](./control-flow). The later chapters cover [functions](./functions), [data types](./structs-and-enums), [interfaces](./methods-and-interfaces), [generics](./generics), [GPU programming](./gpu), [packages](./modules), [testing](./testing), [code generation](./compile-time) and [C interop](./unsafe-and-c).

For a specific question, use the [language reference](/reference/), [memory model](/reference/memory) or [standard library](/reference/std/). Examples marked **Does not compile** show the error codes to expect.

## Platforms and stability

Mk builds native executables for Windows, Linux and macOS, and supports freestanding x86-64 code. Check the [target list](/reference/language/modules-and-build#targets) for architecture support. The language and library can change between 0.x releases. See [module stability](/reference/std/#9-stability) and the [changelog](/development/changelog) when upgrading.
