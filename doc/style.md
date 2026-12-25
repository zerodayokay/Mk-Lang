# Code style

This page says how Mk code is written, the standard library included. Read it once you can write Mk; the [reference](reference.md) and the [cookbook](cookbook.md) show the forms, and this page says which form to choose.

There are two kinds of rule. A **mechanical** rule is one the tools apply for you. A **judged** rule is one no tool can decide, so the author and whoever reads the change hold it.

```sh
mk fix --canonical   # rewrite to the canonical forms
mk fmt               # lay out every file
mk fmt --check       # list unformatted files, change nothing
```

`mk fix --canonical` runs one round per mechanical rule. A round rewrites only what it can prove means the same, and recompiles the result before keeping it. What it cannot prove, it leaves for you. It writes no form newer than the `mk` in `pkg.mk`; `--mk` raises that ([tools](tools.md#mk-fix)). It ends by laying the files out as `mk fmt` does.

## 1. Mechanical rules

| Rule | What it asks for | `mk fix` round |
|---|---|---|
| Value arm | A value chosen by a branch is a value arm, `x := if c { a } else { b }`, not a local declared and then assigned in each arm | `value-arm` |
| Field shorthand | A struct, enum variant, error, or record field whose value is a single identifier with the same name uses shorthand: `Point(x, y)`, not `Point(x: x, y: y)` | `mk fmt`, from `mk` 0.14 |
| Variant of a known enum | Where the enum is known, the variant stands alone: `c == .Red`, `Draw(.Circle(r: 2))`. A value alone on its line in a block keeps the full name, since no statement starts with a dot. An import nothing else uses goes too | `dot-variant`, from `mk` 0.16 |
| Direct reborrowing | Where a concrete reference or slice type is expected, drop the redundant `*` in `&*e` / `mut *e` and write `&e` / `mut e` (keeping `*` on raw pointers and inferred generic calls like `Swap(mut *a, mut *b)`) | `reborrow` |
| Universe `Zero` | Use universe `Zero[T]()` / `Zero()` instead of `std.mem.Zeroed[T]()` (when `mem` is still used elsewhere in the file so the import stays live) | `zero-init` |
| One-pattern test | A `match` with one arm that does something and an empty `_ {}` is `if x is P { ... }`, or `if !(x is P) { ... }` when the empty arm is the pattern's. One that is `true` for the pattern and `false` for the rest is `x is P`. Two arms that both do something stay a `match` | `one-pattern`, from `mk` 0.16 |
| Name in a hole | A record holds what a hole cannot name. `"{n}"` and `"{r.line}"` read the scope, so `(n)` and `(line: r.line)` go, and a call left without a record has none. A field after one that holds a call, a `mut` or a block stays: holes are read before every field, so in `"{m} {n}", (m: Bump(mut n), n)` the hole alone would print the old `n` | `hole-name`, from `mk` 0.16 |
| Field through a reference | A reference is followed by itself: `p.f` and `p.M()`, not `(*p).f` and `(*p).M()`. A raw pointer keeps its `*` | `deref-field` |
| Index of any integer type | An index and a slice bound take every integer type: `xs[i]`, not `xs[int(i)]`. A method that takes an `int`, as `m.At(int(i))`, keeps the conversion, and so does `Cast[int](i)`, which checks | `index-cast` |
| Unused parameter | A parameter needs no use, so there is no `_ = p` for one. A discard with a comment beside or above it stays | `unused-param` |
| Single-statement `else` jump | A single-line `else { return|fail|break|continue ... }` without comments drops its braces: `else return`, `else e fail ...`, `else break`, `else continue` (when the line fits in 100 columns and introduces no parse ambiguity) | `mk fmt`, from `mk` 0.14 |
| Try block | Three or more lines in a row that begin with `try`, or assign from a call that does, and bind no name stand in one `try { }`; fewer do not | `mk fmt`, from `mk` 0.16 |
| Joined condition | An `if` that holds nothing but another `if` is one condition: `if a && b { ... }`, or `if a, x := b { ... }` when a part binds a name | `mk fmt`, from `mk` 0.16 |
| One-line guard | An `if` without an `else` whose body is one `return`, `fail`, `break` or `continue` is one line when it fits: `if n == 0 { return none }` | `mk fmt` |
| Optional-binding loop | `for { x := opt else break; ... }` over a `?T` becomes `for x := opt { ... }` (when single-line, within 100 columns, and `opt` holds no `break` or `continue` of the loop, since the head is outside it) | `for-bind` |
| For over an iterator | A loop over an iterator is `for x in e`, not `var it := e` and `for x := it.Next()`, when `it` is used nowhere else. A record, struct, or array payload is destructured in the loop head | `for-in` |
| Default with else | A default is `e else { v }`. There is no `Or` method | the fix of E0207 |
| No empty record | A `Print` or `Fmt` whose record would be empty has none: `sys.Print("done\n")`, not `sys.Print("done\n", ())` | `short form` |
| Release linear elements | `Free` on a container of linear elements that are not `Free` is `FreeEach` or `FreeEmpty`. A `Set` that would drop a linear value is `Replace` | `release` |
| Errors print themselves | An error that is matched only to print it is printed with a `{e}` hole | `error-format` |
| Layout | Four spaces, one statement a line, braces on the line they open, 100-column wrapping for long signatures and multi-element lists, trailing commas on multi-line lists (omitted on single-line lists and after `..` / `..zero` / `...`) | `mk fmt` |

The value-arm round applies when every arm assigns only that local and nothing else assigns it. The canonical rounds run in order (`value-arm`, `reborrow`, `zero-init`, `dot-variant`, `one-pattern`, `error-format`, `hole-name`, `deref-field`, `index-cast`, `unused-param`, `for-bind`, `for-in`, `manifest-empty`) then `mk fmt`, and again while anything changes, so one `mk fix --canonical` reaches a fixed point. The release round covers `Free` and `Set`. Other calls that would drop a linear value are errors, and the error names the call to use instead.

```mk
// verdict: ok
// value arm, for over an iterator, default with else
enum Shape {
    Circle(r: f64)
    Rect(w: f64, h: f64)
    Empty
}

Name(s: Shape): str {
    kind := match s { // the match is the value
        .Circle { "circle" }
        .Rect(w, h) {
            if w == h { "square" } else { "rect" }
        }
        .Empty { return "nothing" }
    }
    return kind
}

Total(m: &Map[str, int]): int {
    var sum := 0
    for (key, value) in m.Iter() { // the pair is destructured in the head
        if key.StartsWith("#") { continue }
        sum += *value
    }
    return sum
}

Port(text: str): i64 {
    return text.ParseInt() else { 8080 } // 8080 when text is not a number
}
```

```mk
// verdict: ok
// no empty record, and an error prints itself
import std.fs

export Main(sys: &System): WriteError!void {
    text := fs.ReadText(sys.arena, sys.io, "config.txt") else e {
        try sys.PrintErr("config.txt: {e}\n")
        return
    }
    _ = text
    try sys.Print("loaded\n")
}
```

```mk
// verdict: ok
// field shorthand, direct reborrowing, universe Zero / ..zero, else jump, and for-bind
struct Entry {
    key: str
    count: int
    flags: u32
}

struct Queue {
    next: int
    limit: int
}

Queue.Pop(mut self): ?int {
    if self.next >= self.limit { return none }
    v := self.next
    self.next += 1
    return some(v)
}

ReadCount(e: &Entry): int {
    return e.count
}

Process(e: mut Entry, q: mut Queue): int {
    var total := ReadCount(&e) // direct reborrow instead of &*e
    for n := q.Pop() {         // optional-binding loop instead of for { n := q.Pop() else break }
        total += n
    }
    return total
}

Build(key: str, opt: ?int): Entry {
    count := opt else return Entry(key, ..zero) // field shorthand, ..zero, and bare else return
    return Entry(key, count, ..zero)
}
```

```mk
// verdict: ok
// a container of files is closed element by element
import std.fs

CloseAll(a: &Alloc, files: HeapList[fs.File]) {
    files.FreeEach(a, fn(f: fs.File) { f.Abandon() })
}
```

## 2. Judged rules

| Rule | What it asks for |
|---|---|
| Names | Parameters go in the order receiver, arena or allocator, `io`, then the rest. Use the library's [naming words](std/README.md#2-naming): `New`, `Free`, `Get`, `Push`, `Is`, `To`, `As` and the rest. Name a file for what it holds, never for when or by whom it was written |
| Comments | A comment states an invariant, a reference (the algorithm and its source, an RFC section, a Unicode annex) or a reason the code cannot show. History belongs in version control |
| Documentation | Every exported item has a `///` line saying what it does, then what its errors mean, its worst-case cost and what it allocates, in that order, briefly |
| Errors | Error sets are precise: no catch-all where a specific error is known. Report an error with `{e}`. Use `Must()` only where failure is a bug in this module, with a comment saying why it cannot fail, and never on a path that input reaches |
| Ownership | A heap value that owns only allocator memory implements `Free`. One that owns an OS handle or a peer's state does not, and a container of them is released with `FreeEach`. No remove-then-free: `Set`, `Replace` and `GetMut` say what they mean. Use `Swap`, `Replace` and `GetPair`, not a copy made to get around a borrow |
| Callbacks | Pass a capturing literal where the callback runs during the call. Where a callback is kept, follow [Keep a callback for later](cookbook.md#keep-a-callback-for-later). Do not write a context struct that exists only to carry captures |
| Control flow | Use value arms where a value is chosen. Use early `return` and bare `else return` / `else fail` / `else break` / `else continue` for single-statement guard clauses, braced `else { default }` for fallback values, and no `else` after a block that does not fall through. A `Print` hole names a field path, `{r.name}`, rather than a local bound only to be printed |
| Unsafe | Every `unsafe` block's reason states the invariant it relies on. Add an `unsafe` block only when safe code cannot do the job, and say why |
| Tests | `tests_*.mk` files follow this style too. A test's name says the behaviour it checks |
| File size | A file holds one concept. When it grows to hold two, split it |

```mk
// verdict: ok
// names, documentation, errors and control flow
error Empty
error TooLong(len: int)

type NameError = Empty | TooLong

/// Copies `name` into `a` with its spaces trimmed. Fails with `Empty` when
/// nothing is left and `TooLong` past 64 bytes. O(n); allocates n bytes in `a`.
CleanName(a: &Arena, name: str): NameError|OutOfMemory!str from a {
    s := name.Trim()
    if s.Len() == 0 { // guard clauses return early
        fail Empty
    }
    if s.Len() > 64 { fail TooLong(len: s.Len()) }
    return try a.Dup(s)
}
```

```mk
// verdict: ok
// a comment that states an invariant, Swap instead of a copy, and an impl Free
struct Buffers {
    // front is what readers see; back is never shared, so it may be cleared
    front: HeapText
    back: HeapText
}

Buffers.Flip(mut self) {
    Swap(mut self.front, mut self.back)
    self.back.Clear()
}

impl Free for Buffers {
    Free(self, a: &Alloc) {
        Buffers(front, back) := self
        front.Free(a)
        back.Free(a)
    }
}
```

```mk
// verdict: ok
// the unsafe reason names the invariant
FirstByte(p: *u8, len: int): ?u8 {
    if len == 0 { return none }
    var b: u8 = 0
    unsafe "p points to len readable bytes, and len is above 0" {
        b = *p
    }
    return some(b)
}
```

```mk
// verdict: ok
// a test is named for the behaviour it checks
Clamp(x: int, lo: int, hi: int): int {
    return if x < lo { lo } else if x > hi { hi } else { x }
}

test "Clamp keeps a value inside the range unchanged" {
    Assert(Clamp(5, 0, 10) == 5)
}

test "Clamp moves a value below the range up to lo" {
    Assert(Clamp(-3, 0, 10) == 0)
}
```

### Choosing a form

Use the short form when a reader can still see the policy.

- **Construction.** Use a bare field when the local already has the right name. Keep units, conversions and policy choices visible in the constructor. `..zero` gives every omitted field its checked zero value. If a zero limit means “unbounded”, name the limit explicitly. Use a named constructor for defaults that may evolve. See [zero-valid types](reference.md#zero-valid-types).
- **Destructuring.** Use `..` for fields the operation can safely discard. Bind each linear field and show how it ends or who takes it. A generic field may itself be linear. A pattern over a value can move it, so use a borrowed loop and field access when the caller keeps the elements. See [destructuring](reference.md#destructuring).
- **Loops.** Use `for item in xs` for iteration and `for item := try r.Next()` when an error must propagate and only `none` ends the stream. Use `var` in the binding only to change the payload. Keep a guard in the body when it must break or continue that loop. Its own head is outside its scope.
- **Conditions.** Use `x is P` to ask about one pattern, and `match` when two arms or more do something. Use a comma where a part of an `if` binds a name, and `&&` between plain conditions.
- **Failure.** Let the steps of an operation fail with `try`, and handle the error once in the caller. Use a bare jump for a single exit. Keep braces for a fallback value, cleanup or a comment. Keep `onerr` next to acquisition so an early exit has the same cleanup as a later one.
- **Borrows.** At a concrete reference parameter, `&writer` and `mut writer` can reborrow the referent. At an open generic parameter the difference between a reference and its referent matters. Check the inferred type before dropping a `*`.

Here a long-lived table keeps one copy of each distinct word. Looking up a borrowed word costs no allocation. The key passed to `Insert` equals the lookup key and lives in the table's arena. If insertion fails, the arena keeps the copy until the arena is reset or freed. The table still has no entry for the word.

```mk
// verdict: ok
CountWord(a: &Arena, counts: mut Map[str, int], word: str): OutOfMemory!void {
    var entry := counts.Entry(&word)
    if n := entry.Value() {
        *n += 1
        return
    }
    held := try a.Dup(word)
    _ = try entry.Insert(held, 1)
}
```

Name a linear value before passing it to a fallible operation. If `Push` fails, the caller still owns the whole `Input`. An inline constructor would leave no name for that value on the error path. Both the error handler and the loop use `..` to discard the name while taking ownership of the file. After the loop the caller still owns the empty list and must free its storage.

```mk
// verdict: ok
import std.fs

struct Input {
    name: str
    file: fs.File
}

QueueInput(
    a: &Alloc,
    io: Io,
    pending: mut HeapList[Input],
    name: str into pending,
): fs.Error|OutOfMemory!void {
    file := try fs.Open(io, name)
    item := Input(name, file)
    pending.Push(a, item) else e {
        Input(file: handle, ..) := item
        handle.Abandon()
        fail e
    }
}

AbandonPending(pending: mut HeapList[Input]) {
    for Input(file, ..) := pending.Pop() {
        file.Abandon()
    }
}
```

Leaving the file out of the pattern would lose the handle.

```mk
// verdict: reject E0408
import std.fs

struct Input {
    name: str
    file: fs.File
}

TakeName(input: Input): str {
    Input(name, ..) := input // <- E0408
    return name
}
```

### Choosing a form in Mk 0.16

`mk fmt` groups `try` lines, joins nested `if`s and lays out guards. `mk fix --canonical` shortens enum values, format records and one-pattern matches. What is left to you:

- **Let the steps fail and handle the error once.** When several calls in a row need the same kind of handler, move them into a function that fails, and handle its errors in the caller. The steps then read as steps.
- **Test or match.** `x is P` asks one question. Use `match` when two or more cases have something to do, so that a new variant makes the compiler ask about it.
- **Names in holes.** Print a name or a field path directly: `"{r.name}"`. The record is for expressions.

```mk
// verdict: ok
// the steps fail; the caller handles each error once
Report(sys: &System, input: mut Reader): ReadError|WriteError|OutOfMemory!void {
    var piece := try sys.arena.Slice[u8](4096)
    n := try input.ReadAll(mut piece[..])
    var out := sys.Stdout()
    try Print(mut out, "{n} bytes\n")
}

Run(sys: &System, input: mut Reader): int {
    Report(sys, input) else e {
        return match e {
            OutOfMemory { 3 }
            ReadError { 1 }
            WriteError { 2 }
        }
    }
    return 0
}
```

### Close resources on success and failure

Give the caller enough information to decide whether to retry. Opening a file can fail with the shared `Canceled` error. A canceled read through a `Reader` reports `ReadError`, as do invalid UTF-8 and a line that exceeds this example's buffer. Only `none` means end of input. The loop propagates errors so the caller can rely on a successful count covering the entire file. Each line lives in a private scratch arena until the loop resets it. Copy any bytes you need to keep before that reset.

```mk
// verdict: ok
import std.fs

CountNonempty(heap: &Heap, io: Io, path: str): fs.Error|ReadError|OutOfMemory!int {
    var file := try fs.Open(io, path)
    onerr file.Abandon()
    var buf: [4096]u8 = Zero()
    var input := file.Reader(io, mut buf)
    var scratch := try Arena.New(heap)
    defer scratch.Free()
    var n := 0
    for line := try input.Line(&scratch) {
        if line.Len() > 0 {
            n += 1
        }
        scratch.Reset()
    }
    try file.Close(io)
    return n
}
```

`Close` consumes the file on success. The `onerr` covers a failed close as well as earlier failures. `Abandon` cannot be canceled. Keep the [cancellation contract](reference.md#cancellation) of each layer visible, especially when converting errors.

### Reviewing a library change

1. Read the signature at a call site. Identify the owner, the lifetimes in `from` and `into`, the allocator and the value the caller still owns on failure.
2. State the cost in terms of the input that drives it. A deduplicator can take time proportional to all bytes read while keeping storage proportional to distinct keys. Distinguish amortized cost from the cost of growing the table.
3. Check empty input, the exact limit and one beyond. For a mutating operation, test the state after a refused allocation and after retry. For a stream, split a record across reads and check what cancellation consumes. Say which results the caller may still use.
4. For a hot path, write down a property a test can check without a clock. Examples include one hash per insertion, no allocation on a hit and a bounded number of records waiting for output.

## 3. Bringing a file to the style

1. Run `mk fix --canonical`, which formats too, and read the diff.
2. Read the file against the judged rules, and rewrite what falls short. Where `Swap`, `Replace`, `GetPair`, `SplitAt` or `Sweep` replace a workaround, use them.
3. Run the relevant tests by name. For example, `mk test --strict --run "churn" --std std.coll` fails if the selection is empty. Put flags before a package path.
4. Compare the same workload before and after a change to an algorithm, data layout or hot loop. Application packages can use `mk bench`. In this repository use [tools/bench](../tests/bench/README.md) and follow the [timing rules](../CONTRIBUTING.md#timing-tests-and-benchmarks).
