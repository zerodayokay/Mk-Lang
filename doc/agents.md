# Writing Mk without having seen it

This page is for an agent that writes Mk with priors from Rust, Go or Zig. [Habits from other languages](reference.md#16-habits-from-other-languages) in the reference covers syntax: `let`, `?`, `::`, `Some`, `while`. This page covers the next layer: habits that work in those languages and fail in Mk, and how to work with the compiler. Each entry gives the prior, the Mk spelling, the code you get otherwise, and where the rule is written. Before you write a helper or a wrapper to get around one of these codes, look here: the spelling usually exists already.

## 1. Working with the compiler

- **Read the whole diagnostic.** A diagnostic carries facts (`loan:`, `holder:`, `needs:`) and often a `fix (proven)`, `fix (compiles)` or `try:` line that names the spelling. For a code you have not met, `mk explain E0503` prints its trigger and its fix class, with a rejected and an accepted example where one exists. Do not guess from the code's number. [Diagnostics](tools.md#3-diagnostics), [`mk explain`](tools.md#mk-explain).
- **Let `mk fix` write what it can prove.** `mk fix` applies `proven` fixes only, rechecks and repeats. `mk fix --canonical` then applies the [style](style.md) rewrites, and `mk fmt` lays the code out and writes the [short forms](#the-forms-mk-fmt-writes). A `compiles` fix changes what the program does, so you choose it. [Fix classes](tools.md#4-fix-classes).
- **Run some of the tests.** Go has `go test -run` and Cargo takes a filter. Mk has `mk test --run parse`, which runs the tests whose names contain the text. There is no `--filter` flag. A test is `test "name" { }` or `test "name" (sys: &System) { }`, and its name is a string, unique in its module. [`mk test`](tools.md#mk-test), [tests](reference.md#tests).
- **Ask the compiler, not your memory.** `mk query sig F` prints a signature with its flows, error set and contracts. `members T` lists a type's members, and `find unwrap` finds the Mk name for a word from another language. `panics F` lists the panic sites `F` reaches, and `perimeter` lists each package's unsafe code and C. `kind T` says whether a type is plain, unique or linear, and why. `why-live F line` names what keeps a loan alive. [Query API](tools.md#5-query-api).
- **Grep the reference instead of reading it.** `reference.md` is about 15,000 lines. Grep it for an error code (`grep -n E0506 doc/*.md`), a heading, or a signature in [the library surface](reference.md#183-signatures) (`grep -n "^Guard\[T\]\." doc/reference.md`). Each section ends with a table of its error codes.

- **Declare the language version.** A new `pkg.mk` says `mk: "0.16"` (`mk new` writes it). `mk fmt` and `mk fix --canonical` write a form only where that version has it, so under `mk: "0.13"` they write no try blocks and leave `else { return }`. To upgrade a package, run `mk fix --canonical --mk 0.16`, which raises the version and rewrites the code. [`mk fmt`](tools.md#mk-fmt), [`mk fix`](tools.md#mk-fix).

### The forms `mk fmt` writes

Write these at once, and the formatter has nothing to change:

| Form | Instead of |
|---|---|
| `try { ... }` around three or more lines in a row that begin with `try` and bind no name | One `try` per line. Fewer than three lines keep their own `try` |
| `if n == 0 { return none }` on one line, when it fits in 100 columns and has no `else` | The body on a line of its own |
| `x := opt else return`, `else fail E`, `else break`, `else continue` | `else { return }` |
| `if a && b { }`, or `if x := opt, x > 0 { }` when a part binds a name | An `if` that holds nothing but another `if` |
| `Point(x, y)` | `Point(x: x, y: y)` |

`mk fix --canonical` adds what needs types: `.Red` where the enum is known, `"{name} {r.line}"` instead of a record, and `if x is P { }` for a `match` with one arm that does something.

```mk
// verdict: ok
// let the steps fail, and handle the error once in the caller
import std.fs

Export(io: Io, path: str, data: []u8): fs.Error!void {
    var f := try fs.Create(io, path)
    onerr f.Abandon()
    try {
        f.WriteAll(io, data)
        f.Sync(io)
        f.Close(io)
    }
}

Run(sys: &System, path: str, data: []u8): int {
    Export(sys.io, path, data) else e {
        sys.PrintErr("cannot write {path}: {e}\n") else {}
        return 1
    }
    return 0
}
```

An `else` with the same handler after every call is the sign to split the function in this way. The steps then read as steps, and the handler stands in one place.

## 2. Optionals and errors

- **`==` on an optional.** `o == some(1)` and `o == none` are E0308. Bind the value with `if [var] pat := o { ... }`, `for [var] pat := o { ... }`, `x := o else { ... }`, or `x := o else return|break|continue`, or test it with `o.IsNone()`, `o.IsSome()` or `o is some(1)`. [Optionals](reference.md#optionals-t), [`else`](reference.md#else).
- **`x is P` tests, `==` compares.** `s is .Circle(r: 0)` and `F() is err(Bad)` are bools. A test that names a part goes in an `if`, joined by commas: `if s is .Circle(r), r > 3 { }`. After `&&` it is E0101, and `x is y` with a plain name is E0306. [`x is P`](reference.md#x-is-p).
- **`IsErr()` and `IsOk()`.** They do not exist. `F().IsErr()` is E0802, because the result is used before its error is handled. Handle the error with `try`, `else` or `match`. [Results](reference.md#results-et).
- **`return F()` does not pass an error on.** In a function with the same result type as `F`, `return F()` is E0802. Write `return try F()`.
- **`try { ... }` is `try` on each of its lines.** A line is a fallible call or an assignment from one, nothing else (E0101). It is not an exception block: it has no `catch`, opens no scope and has no value. A fallible call among a line's arguments still needs its own `try`. [Try blocks](reference.md#try-blocks).
- **`_ =` does not drop an error.** `_ = F()` on an `E!T` is E0802. Write `_ = F() else { 0 }`, or `F() else {}` for an `E!void`. `_ =` drops a value that is neither linear nor an error, such as the `?E` a release call returns. [Expression statements](reference.md#expression-statements).
- **`onerr` takes an expression or a block.** `onerr _ = F()` is E0101, because `onerr` takes an expression or a block and `_ = e` is a statement. Write `onerr { _ = F() }`. A bare `onerr F()` whose result is not `void` is E0209. A fallible call with nothing linear to release is `onerr F() else {}`. [`onerr`](reference.md#cleanup-on-the-error-path-onerr).

```mk
// verdict: ok
linear struct Conn {
    id: int
}

error Bad

Close(c: Conn): ?Bad { // always consumes c, and reports a failure as a value
    Conn(id: _) := c
    return none
}

Flush(): Bad!void { // a fallible call with nothing to release
    return
}

Transmit(ok: bool): Bad!void {
    c := Conn(id: 1)
    onerr {
        _ = Close(c)
    }
    onerr Flush() else {}
    if !ok { fail Bad }
    _ = Close(c)
}
```

- **A release that can fail does not release on the error path.** A fallible call consumes its by-value argument only when it succeeds. So `onerr Shut(c) else {}`, where `Shut(c: Conn): Bad!void`, leaves `c` unconsumed when `Shut` fails (E0402). Release on an error path with a call that always consumes, such as `f.Abandon()` or a `Close` that returns `?E`. [Fallible calls](reference.md#fallible-calls-consume-only-on-success).
- **A fallible function leaves its by-value arguments to the caller on failure.** The `onerr` above releases a value the function made. Releasing a linear parameter on an error path is E0411, since after a failure the caller still owns it.
- **Error sets are closed and named.** There is no `error` interface and no inferred set. A signature names its set, `type LoadError = NotFound | Denied`, and `try` passes on only errors that the caller's set holds (E0801). Mark a set `open` only when a later release may add members. A `match` outside the package then needs a `_` arm (E0306). `open` lists only errors of its own package: an `open` set holding `OutOfMemory` or `Canceled` is E0706 `open-foreign`. Use a closed union there. [Error sets](reference.md#error-sets), [open sets](codebase.md#open-sets).
- **Reading a failed `Assert`.** The report shows the condition and both sides of a comparison (`left:`, `right:`), so write `Assert(got == want)`, not `Assert(Same(got, want))`, and print nothing by hand. [A failed `Assert`](reference.md#a-failed-assert).
- **Asserting a failure in a test.** Errors have no `==` (E0308). Test the result with `is` inside `Assert`, naming the error or the value.

```mk
// verdict: ok
error Short(need: int)
error BadTag(tag: u8)

type DecodeError = Short | BadTag

Decode(b: []u8): DecodeError!u8 {
    if b.Len() < 2 { fail Short(need: 2) }
    if b[0] != 7 { fail BadTag(tag: b[0]) }
    return b[1]
}

test "Decode rejects one byte as Short" {
    one: [1]u8 = [7]
    Assert(Decode(one[..]) is err(Short(need: 2)))
    two: [2]u8 = [7, 9]
    Assert(Decode(two[..]) is ok(9))
}
```

## 3. Borrowing shapes that compile

Mk tracks loans on values and has no lifetime parameters ([why](rationale.md#why-no-lifetime-parameters)). Some shapes that a Rust programmer writes with a lifetime parameter are rejected, and the fix is usually a different shape, not an annotation.

- **Reborrowing `mut T` to `&T` or `mut []T` to `[]T`.** Where a concrete `&T`, `mut T`, `[]T`, or `mut []T` is expected, write `&p` or `mut p` directly (no `*` needed; `&*p` and `mut *p` stay valid and are still required for raw pointers `*T` and generic parameters like `raw.Of(&*st)` or `Swap(mut *a, mut *b)`). Without an expected type or under a generic parameter, `&p` and `mut p` stay references to references (`&&T`, `mut &T`). [References](reference.md#references-t-and-mut-t).
- **An element of a list can be pushed back in one call.** `try list.Push(list[0])` and `F(mut xs, xs[0])` compile for a plain element: the value is copied before the exclusive borrow is formed, as in `list.Push(list.Len())`. No local is needed. [Order of evaluation](memory.md#r13-order-of-evaluation).
- **A reference into a list does not survive growth.** `first := &list[0]`, then a `Push`, then a use of `first` is E0501, and so is a copied record that holds such a reference. Copy the value out, keep the index, or take the reference after the push.
- **Two elements at once come from `GetPair`.** `mut xs[i]` and `mut xs[j]` conflict (E0501) even when `i != j`. `if p := xs.GetPair(i, j) { Swap(mut *p.a, mut *p.b) }` works, and gives `none` for equal or bad indices. `Swap(p.a, p.b)` is E0409. [Views](std/core.md#views-into-a-slice).
- **A comparison may not use the list it sorts.** `xs.Sort(fn(...) { ... xs.Len() ... })` conflicts with the receiver (E0504 or E0501). Compute the length before the call and capture that.
- **A generic `T` parameter moves a `mut` reference.** `F(r)` lends `r` when the parameter is declared `mut U`, and moves it when it is declared `T`. Write `F(mut *r)` to keep `r`. [Reborrowing](memory.md#r12-reborrowing).
- **`from` and `into` may be left out only on a private function.** The compiler infers them from a private body, for callers in the same module. An exported function, an interface method, a method in an `impl` block and a `fn` type must write them where the types do not settle them (E0601, E0604). [Private functions](memory.md#r9-result-sources).
- **Storing into an arena's list stores into the arena.** A reference to a local pushed into a `List` on `sys.arena` is E0505 at the first `Push`. Store the value, or use an arena that ends inside the function. [`into`](memory.md#r11-into-and-q-into-p).
- **Explicit zeroing and field shorthand.** Use `Zero[T]()` / `Zero()` (no import needed) for zero-valid types, `Foo(name: "hi", ..zero)` when only the omitted fields are zero-valid, and `Point(x, y)` shorthand when a local matches the field name. Non-identifier positional args (`Point(1, 2)`) remain E0305, and `Zero` rejects `str`, slices, references, `Linear` types, and structs with `invariant` (E0701). [Zero-valid types](reference.md#zero-valid-types), [Structs](reference.md#structs).
- **`.Variant` where the type is known.** Write `.Red` for `Color.Red`, and `.Circle(r: 2)` for `Shape.Circle(r: 2)`, wherever the expected type is that enum: an argument, a field, an element, `return`, an assignment, a declaration with a type, a value arm, the other side of `==`. `x := .Red` is E0711, and a statement cannot start with a dot, so a value alone on its line keeps the full name (E0101). [Enums](reference.md#enums).
- **Partial destructuring skips `Plain` and `Unique`, never `Linear`.** `S(a, ..) := x` and `S(..) := x` work in destructuring, `if`/`for` patterns, and `match`, skipping `Plain` and droppable `Unique` fields (like `List[int]`), while skipping or `_`-discarding a `Linear` or unbounded generic field is E0408. [Destructuring](reference.md#destructuring).
- **Pass a reference to the call that needs it.** Rust code stores `&T` through a setter. In Mk, a struct that already holds a loan from a parameter cannot take a local's loan through an `into self` setter: the loan checker treats the store as reaching the caller's memory (E0505). Pass the reference as a parameter of the method that uses it, or build the struct with both loans at once: `Pool.New(a: &Arena, log: &Log): Pool from a, log`. A struct that holds no other loan can take the setter. [`into`](memory.md#r11-into-and-q-into-p).

```mk
// verdict: reject E0505
struct Log {
    n: int
}

view struct Pool {
    a: &Arena
    log: ?&Log
}

Pool.Attach(mut self, log: &Log into self) {
    self.log = some(log)
}

Run(a: &Arena) {
    var p := Pool(a, log: none)
    l := Log(n: 1)
    p.Attach(&l) // <- E0505
    Use(&p)
}
```

- **Name the field a result comes through.** A result that comes through a borrowed field should say `from self.data`, not `from self`. `from self` keeps the whole receiver borrowed, so a caller that returns the result is E0603. On an exported accessor, E0601 offers `from self` as a fix that compiles. That fix is not proven, and `from self.data` is the one to write. [Where a result comes from](memory.md#r10-where-a-result-comes-from).

```mk
// verdict: reject E0603
struct Batch {
    data: []u8
    pos: int
}

Batch.Rest(&self): []u8 from self { // write: from self.data
    return self.data[self.pos..]
}

Tail(data: []u8): []u8 {
    b := Batch(data, pos: 1)
    return b.Rest() // <- E0603
}
```

- **An exported struct states its kind.** Private fields can make a struct a carrier of loans, linear, or interior-writable, and another module cannot see them. So an exported struct must say `plain view`, `view`, `linear view` or `linear mut view` (E0410). You do not have to work it out: the `needs:` line of the diagnostic names the words, and `mk fix` writes them. A private `[]u8` or `&Heap` gives `plain view`. A `List`, an atomic or a `Mutex[int]` gives `view`, and a `Mutex` of a linear value or an owned `Arena` gives `linear mut view`. [Exported kinds](reference.md#exported-kinds).
- **Layers over a value are generic structs.** A wrapper holds the value below it by value, `Layer[I: Sink] { inner: I }`, with `impl[I: Sink] Sink for Layer[I]`. To lend state the caller owns, hold it by `mut` reference: `ByRef[S: Sink] { inner: mut S }`. When the stack is no longer used, its loans end and the caller reads its state directly.

```mk
// verdict: ok
interface Sink {
    Put(mut self, x: int)
}

struct Model { // state the caller owns
    sum: int
}

impl Sink for Model {
    Put(mut self, x: int) {
        self.sum += x
    }
}

struct Doubler[I: Sink] { // a layer: holds the sink below it by value
    inner: I
}

impl[I: Sink] Sink for Doubler[I] {
    Put(mut self, x: int) {
        self.inner.Put(2 * x)
    }
}

view struct ByRef[S: Sink] { // lends a caller-owned sink to a stack
    inner: mut S
}

impl[S: Sink] Sink for ByRef[S] {
    Put(mut self, x: int) {
        self.inner.Put(x)
    }
}

Run(): int {
    var m := Model(sum: 0)
    var st := Doubler(inner: ByRef(inner: mut m))
    st.Put(1)
    st.Put(2)
    return m.sum // st is not used again, so its loan of m has ended
}
```

- **Drop a stack, do not take it apart.** Once a stack has been used through `mut`, a layer taken out of it, by an `Into(self)` method or by a destructure, still borrows what the whole stack borrowed. An inner sink taken out of a layer over `pool` still borrows `pool` (E0502 at the next write to `pool`). Let the stack die and build a new one over the same state. [Values hold loans](memory.md#r7-values-hold-loans).
- **A value moved out through a lock guard keeps the lock's loan.** `full := Replace(g.Mut(), fresh)` under `Mutex.Lock` gives a `full` that still borrows the struct that holds the mutex, so freeing or moving that struct while `full` lives is E0503. This is a current limitation of the loan checker, not a language rule. The same `Replace` on a plain field compiles. Until it is lifted, keep the buffers where they are: work on them under the guard, or keep two in the shared struct and switch an index between them. [Mutexes](reference.md#mutexes).

## 4. Literals and constants

- **Borrowed arrays coerce to slices.** `&[N]T` coerces to `[]T` and `mut [N]T` coerces to `mut []T`, while bare `[N]T` is E0301. When a `[]T` is expected, `&[]`, `&[1, 2]` and `&[0; N]` adapt their element type to `T` (`Count(&[])` and `Sum(&[1, 2])` work directly; bare `Count([])` is E0711 and `[1, 2][..]` defaults to `[]int`, E0301 against `[]u8`). [Slices](reference.md#slices-t-and-mut-t).
- **Golden bytes are a `const` slice or `&ConstArr`.** An array constant is a value, so `Golden[..]` on a `const Golden: [4]u8` slices a temporary copy, and `g := Golden[..]` is E0506 once `g` outlives the statement. Either declare `const Golden: []u8 = [...]` (in a `const` initializer an array literal is static data) or borrow the array constant with `&Golden` (which points at its static data without copying). [Static slices](reference.md#compile-time-arenas-and-static-slices).
- **A `mut []T` is not a `[]T`.** Read a mutable slice through `s[..]` or `&s`: `Sum(s)` is E0301. For an array, write `a[..]` or `&a` to read it and `mut a[..]` or `mut a` to write it. `mut page[..512]` lends one region of a buffer. [Slices](reference.md#slices-t-and-mut-t).
- **Choose how to narrow.** `u8(n)` of an `int` is E0303. `Cast[u8](n)` panics when `n` does not fit, and `Trunc[u8](n)` keeps the low 8 bits. Check outside input against the range and `fail` before you `Cast` it. [Conversions](reference.md#conversions).
- **Name values in the format.** Write `"{name} {r.line}"`, not a record that repeats them. The record is for expressions, `(count: xs.Len())`. This needs the literal in the call: a named format reads only its record. [Names in holes](std/core.md#names-in-holes).
- **Text is bytes.** `s.Len()` counts bytes, and `s[i]` is E0308. Use `s.Byte(i)` or `s.AsBytes()` for ASCII formats and `for c in s.Scalars()` for characters. `s[a..b]` takes byte offsets, and panics when one falls inside a character. [Strings](reference.md#strings-str), [a hex parser](std/core.md#bytes-characters-and-hex-digits).
- **No tuples.** A function returns a record with named fields, `(lo: int, hi: int)`, and `(int, int)` is E0101. Records match by field name, so returning `(left: ..., right: ...)` where `(head: ..., tail: ...)` is expected is E0301. Take a fixed array apart by position with `[a, b] := xs`. A `mut` sub-slice is `(mut buf[i..])`, since `buf[i..]` is a shared view (E0507). [Destructuring](reference.md#destructuring).

```mk
// verdict: ok
const Golden: []u8 = [0x4D, 0x4B, 0x01, 0x00]

struct Entry {
    id: int
}

Count(entries: []Entry): int {
    return entries.Len()
}

Sum(b: []u8): int {
    var s := 0
    for x in b {
        s += int(x)
    }
    return s
}

Halves(buf: mut []u8, at: int): (head: mut []u8, tail: mut []u8) from buf {
    (left, right) := (mut buf[at..]).SplitAt(1)
    return (head: left, tail: right)
}

Check(): int {
    magic := Golden[0..2] // a slice of static data: it may be kept
    none_yet: [0]Entry = []
    two: [2]u8 = [1, 2]
    [a, b] := two
    return Sum(magic) + Count(none_yet[..]) + Sum(two[..]) + int(a) - int(b)
}
```

## 5. Names

Locals, parameters and fields are `snake_case`. Functions, methods, types, variants, errors, constants and globals are `PascalCase`, exported or not (E0207).

| You wrote | Write in Mk | Code |
|---|---|---|
| An item named `Plain`, `Send`, `Share`, `Freeze`, `Zero`, `Target`, `Cast` or `Assert`, or a local, parameter or field named `fields` or `some` | Another name (`columns`, `found`): these are universe names. A variant or a method may use one | E0102 |
| A local or parameter named `view`, `gen`, `scope`, `type` or `test` | A name that says what it holds (`batch`, `generation`): these are keywords | E0102 |
| `x := 4` inside a block that already has `x` | A new name: no local hides another | E0206 |
| `_x` for a value you mean to ignore | `_ = e`, or `_` in a pattern | E0207 |
| A local or an import never used | Remove it. A parameter may go unused, with no `_ = p` | E0208 |

[Names](reference.md#names), [keywords](reference.md#keywords), [bindings](reference.md#bindings).

## 6. Interfaces and `dyn`

- **`impl` is explicit.** A type with an interface's methods does not meet the bound without `impl I for T { }` (E0701). [`impl`](reference.md#impl).
- **Runtime hooks are `gen dyn.Of` and `gen dyn.OfShared`.** `gen dyn.OfShared(Hook)` declares `HookDynShared`, a copyable value that holds any `&T` where `T: Hook + Share`. A hook field is never null, so give the interface a no-op implementation and install it as the default. A method with a flow clause cannot go through a table (E0903 at the interface), so a hook cannot return a borrow: it appends to a builder the caller owns and passes `mut`. [std.dyn](std/dyn.md#interfaces-it-refuses).

```mk
// verdict: ok
import std.dyn

interface Describer {
    Describe(&self, id: int, out: mut Text): OutOfMemory!void
}

gen dyn.OfShared(Describer)

struct NoDescriber { // the default when nothing is installed
}

impl Describer for NoDescriber {
    Describe(&self, id: int, out: mut Text): OutOfMemory!void {
        try out.Push("?")
    }
}

Report(a: &Arena, d: DescriberDynShared, id: int): OutOfMemory!str from a {
    var out := Text.New(a)
    try d.Describe(id, mut out)
    return out.Done()
}

Default(a: &Arena): OutOfMemory!str from a {
    blank := NoDescriber()
    return try Report(a, DescriberDynShared.Of(&blank), 1)
}
```

- **Generic bodies call methods, not operators.** Under `T: Eq` or `T: Ord`, `a == b` and `a < b` are E0703. Write `a.Eq(&b)` and `a.Less(&b)`. A by-value `T` may be linear, so a body that drops one needs `T: Plain` (E0402). [Bounds](reference.md#bounds).

## 7. `Io`, simulation and concurrency

- **Every effect goes through an `Io`.** A function can wait, read the clock (`time.Now(io)`) or open a file only through an `Io` it is given. It takes `io: Io` after the receiver and the allocator, and `Main` passes `sys.io` down. [`Io` and waiting](reference.md#io-and-waiting).
- **Test with `std.sim`.** Pass `s.Io()` from `sim.Sim.New(a, seed)` where production passes `sys.io`. One seed gives one interleaving, so a failing seed replays. A wait nothing can end is reported at once as `Canceled`, not a hang. [Scheduling](std/sim.md#scheduling).
- **A `Spin` is never held across a wait.** `Spin.Lock` spins and never suspends. If the holder waits on its `Io`, another task on the same carrier that then spins on the lock never lets the holder run again. The compiler does not check this: hold a `Spin` for a few steps, and use `Mutex` when the section waits. [Spin](std/atomic.md#spin).
- **Check, then park, without losing a wake.** `Atomic.Wait(io, expected)` parks only while the word still holds `expected`, and may return early. For a condition wider than a 4-byte word, keep an epoch word: load it, check the condition, then wait on the epoch. The side that changes the condition bumps the epoch after the change, then wakes.

```mk
// verdict: ok
import std.atomic

struct Progress {
    done: atomic.Atomic[u64]
    epoch: atomic.Atomic[u32] // bumped after every change of done
}

Progress.WaitFor(&self, io: Io, n: u64): Canceled!void {
    for {
        e := self.epoch.Load(atomic.Acquire) // before the check
        if self.done.Load(atomic.Acquire) >= n { return }
        try self.epoch.Wait(io, e) // returns at once if Advance ran since the load
    }
}

Progress.Advance(&self, n: u64) {
    self.done.Store(n, atomic.Release)
    _ = self.epoch.FetchAdd(1, atomic.AcqRel)
    self.epoch.Wake(true)
}
```

- **Tasks live in a `scope`, and cancellation is an error.** `go` works only as `s.go F(...)` inside `scope s := io.Scope() { }`, and the block waits for its tasks, so a task may borrow from its parent's stack. `s.Cancel()` makes the cancellable operations under the scope fail, most with `Canceled`, an ordinary member of their error sets: pass it on or handle it. [Scopes](reference.md#scopes), [cancellation](reference.md#cancellation).

## 8. Cleanup

- **Check the cleanup paths before shortening a lifetime.** Use `mk query lifetimes F line --json` and `mk query cleanup-paths F --json`. Preview whole statements with `mk query extract-scope F first last --json` and review any earlier cleanup. Run `mk query lifetime-lints .` for the package. See [lifetime tools](tools.md#57-lifetime-tools).
- **A standalone block gives locals a shorter lifetime.** Put a lock and `defer g.Unlock()` inside `{ ... }` to unlock before the next operation. Use [temporary scopes](memory.md#temporary-scopes) for scratch arenas too.
- **No destructors.** Nothing runs at the end of a scope unless you wrote it. A `linear` value must be consumed on every path, by a call that takes it by value or by a destructure (E0402). [Linear values](memory.md#r2-linear-values-are-consumed-exactly-once-on-every-path).
- **`defer` and `onerr` are one stack.** `defer` runs at every exit and `onerr` only at an error exit: a `fail`, or a `try` that passes an error on. A `return`, `break` or `continue` is never an error exit, also inside an `else` handler: release the value before `else break`. At an exit, the pending ones run in reverse order. An `onerr` for a value that has already moved is skipped. [`onerr`](reference.md#cleanup-on-the-error-path-onerr), [`defer`](reference.md#defer).
- **One `onerr` per linear value.** One `onerr` that releases two values is E0807. A `defer` or `onerr` body cannot `try`, `fail` or `return` (E0806).
