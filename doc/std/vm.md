# std.vm

`std.vm` reserves, commits and protects address space by the page, and makes memory for generated code. It is for programs that manage memory below the level of an allocator: a JIT, a garbage collector's heap, a sandbox's cage, an arena that grows in place. Everything else should use the [allocators](README.md#3-memory-allocators-and-arenas).

Every function and method of `std.vm` is callable only in `unsafe` (E1101). A `Region` hands out raw addresses whose pages may be inaccessible, and a `CodeRegion` runs whatever bytes it is given. A module that uses it needs permission in its manifest's `unsafe_modules` ([packages](../packages.md#2-the-manifest)).

```mk
// verdict: parse
import std.vm
```

## Contents

- [The main pieces](#the-main-pieces)
- [Regions](#regions)
- [Code regions](#code-regions)
- [Shared memory](#shared-memory)
- [Tasks](#tasks)
- [Errors](#errors)
- [Memory and cost](#memory-and-cost)
- [Examples](#examples): [reserve and commit](#reserve-and-commit), [generate and run code](#generate-and-run-code), [grow a code space](#grow-a-code-space), [share memory across processes](#share-memory-across-processes)
- [API](#api)

## The main pieces

| Task | Use |
|---|---|
| Find the page size | `PageSize` |
| Reserve address space | `Reserve`, which returns a `Region` |
| Make pages usable, or drop them | `Region.Commit`, `Region.Decommit` |
| Make pages read-only or inaccessible | `Region.Protect` with a `Prot` |
| Give the space back | `Region.Release` |
| Memory for generated code | `CodeRegion.New` (committed), `CodeRegion.Reserve` (committed by the page) or `CodeRegion.ReserveAligned` (committed by the page, at an aligned address) |
| Add or drop code pages | `CodeRegion.Commit`, `CodeRegion.Decommit` |
| Write code, then run it | `CodeRegion.Edit`, `CodeRegion.EditRange` -> `CodeWriter` (`Bytes`, `Flush`, `Done`), then `CodeRegion.Entry` |
| Register JIT unwind data | `CodeRegion.RegisterUnwind`, `CodeRegion.UnregisterUnwind` |
| Emit code on several tasks at once | `CodeRegion.Split` -> `CodeSlice` (`Entry`, `Commit`, `Decommit`, `Edit`, `EditRange`, `Done`) |
| Shared memory across processes | `SharedRegion.New`, `SharedRegion.FromHandle`, `SharedRegion.FromFile`, `SharedRegion.AsFile`, `SharedRegion.Handle`, `SharedRegion.Size`, `SharedRegion.View`, `SharedRegion.Release` |
| Tear-safe peer byte transfer | `VolatileSlice` (`Len`, `Slice`, `CopyIn`, `CopyOut` over `raw.AtomicCopy`) |

## Regions

A `Region` is reserved address space: a range of addresses that nothing else in the process will use, with no memory behind it yet. Reserving costs no memory, so a program can reserve gigabytes and commit only what it touches.

- `Commit(offset, len)` makes pages read-write. A newly committed page reads as zero and counts against the OS's commit limit. Pages already committed keep their contents and protection.
- `Decommit(offset, len)` drops the pages' contents and their commit charge. The addresses stay reserved, and an access faults until the next `Commit`.
- `Protect(offset, len, p)` sets committed pages to `None`, `Read` or `ReadWrite`. A page that is not committed is `Os(487)` on every target.
- `Prot` has no executable value: no page of a `Region` can run code.
- Offsets and lengths are whole pages inside the region, else `Misaligned`; for `Decommit`, which cannot fail, it is a panic with code 2.
- A `Region` is linear: end it with `Release`, which gives back the whole range.

Two tasks that commit overlapping ranges at once must exclude each other themselves.

## Code regions

A `CodeRegion` is memory for code that the program generates, enforcing W^X on every target: no page is ever writable and executable at once.

1. Open an exclusive write window with `var w := try c.Edit()` (or `try c.EditRange(offset, len)` for a single page-aligned range).
2. Write the bytes into `w.Bytes()`.
3. Call `w.Flush(offset, len)`, the instruction-cache flush.
4. Close the window with `w.Done()` (or `defer w.Done()`).
5. Optionally register unwind metadata with `try c.RegisterUnwind(offset, len)` so panics, stack unwinding and hardware fault backtraces walk through JIT frames (removed explicitly by `UnregisterUnwind()` or automatically by `Release()`).
6. Turn `c.Entry(offset)`, the executable address, into a `fn` value with `raw.FnFromAddr[F](...)`, and call it.

- `CodeWriter` is linear and borrows `CodeRegion` mutably (`mut self`), so the compiler prevents forgetting `Done` (E0402), prevents holding `w.Bytes()` past `Done` (E0503), and prevents calling `Entry`, `Commit`, `Edit`, `RegisterUnwind`, `UnregisterUnwind` or `Release` while a write window is open.
- Do not hold a `CodeWriter` across an `Io` wait or task suspension: on arm64 macOS JIT write protection belongs to the calling OS thread, so resuming on another carrier would leave the original carrier write-enabled.
- `CodeRegion.New(size)` commits every page ready to execute at `Entry`. `CodeRegion.Reserve(size)` commits none, and `Commit(offset, len)` adds committed pages as code grows. A write to a page not committed faults, and so does a read or call into one (a call faults as a fault in a code region).
- `CodeRegion.ReserveAligned(size, align)` is `Reserve` with `Entry(0)` a multiple of `align`, a power of two: a JIT can find a code address's region by masking. An `align` past the page size (past 64 KiB on Windows) holds `align` more bytes of address space, never committed.
- `Decommit(offset, len)` takes committed pages away: their contents go and any access faults until `Commit` takes them again, when they read as zero. On Linux and macOS their memory goes back to the OS. Windows cannot decommit part of a section, so there the pages are made inaccessible and their contents marked unwanted (`MEM_RESET`: the OS may drop them from memory without writing them to the paging file), they keep their commit charge until `Release`, and `Commit` zeroes them when it takes them back. `Decommit` touches no page, so decommitting pages that were never written brings none into memory.
- A fault in a code region goes to the fault filters of [std.runtime](runtime.md#fault-filters), never to Mk's report of a fault in Mk code. The runtime tracks live code regions in a dynamically growable lock-free table with no fixed region count cap.
- `Entry` panics with code 2 for an offset outside `[0, Size())`.
- `Split(offset, len)` claims whole pages of a region as a `CodeSlice`, a linear handle: only its holder commits, decommits and writes them (`Commit`, `Decommit`, `Edit`, `EditRange`, with offsets in the slice), and `Done` gives them back. No two live slices share a page: a `Split` that overlaps one fails with `Os(170)` (Windows' `ERROR_BUSY`, the same code on every target) and claims nothing. A slice borrows the region shared, so `Entry` and further `Split`s stay open while it lives, and the region's `Edit`, `EditRange`, `Commit`, `Decommit` and `Release` wait until every slice is done (E0501, E0503). So compiler tasks can each emit into their own slice while other tasks run code anywhere in the region.
- On Windows a code region is a pagefile-backed section mapped twice (the writable view read-write and never executable, the executable view read-execute and never writable throughout, so `Edit`, `EditRange` and `Done` perform zero `VirtualProtect` system calls); on Linux a memfd mapped twice the same way (`Edit`, `EditRange` and `Done` perform zero `mprotect` system calls); on arm64 macOS a `MAP_JIT` mapping whose write-vs-execute mode switches per thread through `pthread_jit_write_protect_np` when the host supports it (other threads stay in execute mode while one thread edits), falling back to a private anonymous mapping toggled between read-write during `Edit` and read-execute outside it via `mprotect` (as on x86_64 macOS) when per-thread JIT write protection is unavailable or `MAP_JIT` is refused by policy.

## Shared memory

A `SharedRegion` maps page-aligned shared memory that survives handle duplication into another process and never forms `&[u8]` or `mut []u8` slices over untrusted peer pages:

- **Backing object:** On Linux, `memfd_create` with `F_ADD_SEALS(F_SEAL_SHRINK)` so a peer cannot truncate a mapped region underneath `SIGBUS`; on Windows, a pagefile section via `CreateFileMappingW` + `MapViewOfFile` (passing or adopting handles via [`std.net`](net.md) `WinPipe` / `DuplicateHandle`, verified via `VirtualQuery`); on macOS, `shm_open` + immediate `shm_unlink` + `ftruncate` + `MAP_SHARED`. On Linux and macOS, `AsFile` and `FromFile` bridge descriptors to `net.Stream.SendHandles` / `RecvHandles` and `proc.Command.handles` / `proc.Inherited`.
- **Tear-safe access:** `SharedRegion.View()` returns a `VolatileSlice` borrowing `&self`. `VolatileSlice.CopyIn(offset, dst)` and `VolatileSlice.CopyOut(offset, src)` move bytes exclusively with relaxed atomic word/byte loops (`raw.AtomicCopy`) so concurrent peer writes cannot produce slice aliasing UB, and `Slice(offset, len)` narrows the bounds while still borrowing `&VolatileSlice`.
- **Ownership:** `SharedRegion` is linear (`Release`), `Send` and `Share`. `VolatileSlice` is `view` (neither `Send` nor `Share`) and cannot outlive its `SharedRegion`.

## Tasks

A reservation, shared region or code mapping belongs to the process, not to a thread, on every target, so the owners cross tasks ([R17](../memory.md#r17-tasks)):

| Type | `Send` | `Share` | Why |
|---|---|---|---|
| `Region` | yes | yes | Derived: it keeps its addresses as `uint`, and its commit bitmap is atomic. Tasks that change overlapping ranges at once exclude each other themselves |
| `SharedRegion` | yes | yes | Asserted: the backing mapping stays open until linear `Release`, and concurrent peer-safe `CopyIn` / `CopyOut` run through `VolatileSlice` |
| `VolatileSlice` | no | no | `view` slice over untrusted peer pages borrowing `&SharedRegion`, preventing it from outliving `Release` |
| `CodeRegion` | yes | yes | Asserted, since it holds the views as raw pointers. Every change takes `mut self` or `self`, and `Size` and `Entry`, its `&self` methods, only read. So a code space can sit behind a `Mutex` or `atomic.Spin` that compile tasks share, and many tasks can run its code through a `&` |
| `CodeSlice` | yes | yes | Asserted: it changes only its own pages, through OS calls that are safe beside calls on other pages and atomic bitmap words, and its `&self` method, `Entry`, only reads. It borrows its region, so it lives inside a `scope` that joins before the region changes |
| `CodeWriter` | no | no | arm64 macOS's JIT write mode belongs to the thread that opened the window, so a writer stays on its task: it holds a raw pointer to its region and asserts nothing (E1001, E1002) |
| `Prot`, `Error` | yes | yes | Plain values |

- The checker lets `w.Bytes()`, a `mut []u8`, go to a task, but do not pass it: the slice borrows `w`, so the scope's join, a wait, comes before `Done`, which holds the window across a task suspension. On arm64 macOS with `MAP_JIT` a write from a thread other than the one that opened the window also faults. Write the bytes on the task that holds the `CodeWriter`.
- While one task edits a region, others may still call entries they took before, into code the window leaves alone. On Windows, Linux and arm64 macOS with `MAP_JIT` that code stays executable throughout. On x86_64 macOS and the arm64 `mprotect` fallback, the edited pages are read-write and not executable until `Done`, so a call into them faults: exclude the callers there for the length of the window.

## Errors

`vm.Error` is open. A `match` on it outside std needs a fallback arm. It currently has four members:

| Member | Meaning |
|---|---|
| `Misaligned` | An offset, length or size is not whole pages (or 4-byte / 12-byte aligned for `RegisterUnwind`), or is outside the region |
| `OutOfMemory` | The OS has no such range, or refuses the commit charge (including dynamic region or unwind metadata slabs) |
| `Unsupported` | This target cannot do it |
| `Os(code)` | Any other refusal, with the OS's code (`GetLastError` on Windows, `errno` on Linux and macOS); `Os(487)` for a page that is not committed and `Os(170)` for a `Split` over a live slice's page, on every target |

A `Commit` that fails part way leaves the pages it committed before the failure committed.

## Memory and cost

`std.vm` never allocates from a Mk allocator. A `Region` keeps one bit per page in a bitmap of its own, a second reservation rounded up to a page. That is one page for up to 128 MiB of 4 KiB pages, 1 MiB for 32 GiB. On Linux the reservation is made with `MAP_NORESERVE`, so even a 32 GiB reservation costs no commit charge, and the bitmap is not charged either. On Windows the bitmap is charged. A `CodeRegion` keeps two such bitmaps in one reservation, which pages are committed and which a live `CodeSlice` holds; `Split` and `CodeSlice.Done` cost one atomic operation per 64 pages and no system call.

`Reserve` and `Release` are a few system calls. `Commit`, `Decommit` and `Protect` cost one system call per run of pages they change, plus a scan of the bitmap at 64 pages per word. `CodeRegion.Edit`, `CodeRegion.EditRange` and `CodeWriter.Done` are O(1) with zero protection system calls on Windows, Linux, and arm64 macOS when `MAP_JIT` per-thread write protection is active; on x86_64 macOS and arm64 macOS fallback they cost one system call per run of committed pages (or one `mprotect` call for `EditRange`) plus the bitmap scan.

## Examples

These programs use `unsafe`, so they run as the root module of a package whose `pkg.mk` lists it, for example:

```mk
// verdict: parse
const Package = pkg.Package(
    name: "demo",
    bins: [pkg.Bin(name: "demo", root: "src", subsystem: "console")],
    unsafe_modules: ["src"],
)
```

with the program in `src/main.mk`, run with `mk run .`.

### Reserve and commit

```mk
// verdict: ok
import std.raw
import std.vm

export Main(sys: &System): vm.Error|WriteError!void {
    unsafe "every address used below is inside r and committed read-write" {
        page := vm.PageSize()
        // Reserve 1 GiB of address space. No page is committed yet, so this
        // costs no memory.
        var r := try vm.Reserve(1 << 30, page)
        onerr r.Release()
        try r.Commit(0, page) // the first page: read-write, all zeros
        p := raw.FromAddr[u64](r.Base())
        try sys.Print("fresh page reads {v}\n", (v: raw.Read(p)))
        raw.Write(p, 1234)
        try sys.Print("after a write: {v}\n", (v: raw.Read(p)))
        r.Decommit(0, page) // contents and charge dropped, no access
        try r.Commit(0, page)
        try sys.Print("recommitted page reads {v}\n", (v: raw.Read(p)))
        match r.Protect(page, page, vm.Prot.Read) { // the second page is not committed
            ok(_) {}
            err(e) { try sys.Print("Protect of an uncommitted page: {e}\n", (e)) }
        }
        r.Release()
    }
}
```

```text
$ mk run .
fresh page reads 0
after a write: 1234
recommitted page reads 0
Protect of an uncommitted page: Os(code: 487)
```

- `raw.FromAddr` turns an address into a pointer; reads and writes through it are the `unsafe` block's to justify.
- `onerr r.Release()` gives the space back if a later line fails, which the compiler requires of a linear `Region`.

### Generate and run code

```mk
// verdict: ok
import std.raw
import std.vm

// x86-64 machine code for a function that returns n: mov eax, n; ret.
WriteReturn(w: mut []u8, at: int, n: u8) {
    code: [6]u8 = [0xB8, n, 0, 0, 0, 0xC3]
    (mut w[at..at + 6]).CopyFrom(code[..])
}

// EmitReturn opens an exclusive write window, writes and flushes a function,
// and re-seals the region on exit via defer w.Done().
EmitReturn(c: mut vm.CodeRegion, at: int, n: u8): vm.Error!void {
    unsafe "at..at + 6 lies inside the committed code region" {
        var w := try c.Edit()
        defer w.Done()
        WriteReturn(w.Bytes(), at, n)
        w.Flush(at, 6)
    }
}

export Main(sys: &System): vm.Error|WriteError!void {
    unsafe "the region holds whole functions at offsets 0 and 64, flushed before each call" {
        var c := try vm.CodeRegion.New(4096) // committed whole, sealed
        onerr c.Release()
        try EmitReturn(mut c, 0, 42)
        f := raw.FnFromAddr[fn(): u32](c.Entry(0)) // run through the executable view
        try sys.Print("f() = {v}\n", (v: f()))

        try EmitReturn(mut c, 64, 7) // open a second write window for a second function
        g := raw.FnFromAddr[fn(): u32](c.Entry(64))
        try sys.Print("g() = {v}\n", (v: g()))
        c.Release()
    }
}
```

```text
$ mk run .
f() = 42
g() = 7
```

- The bytes are x86-64 machine code.
- A `fn` value made by `raw.FnFromAddr` is dead after `Release`.
- [Resume from a fault](runtime.md#resume-from-a-fault) uses a code region with a fault filter.

### Grow a code space

```mk
// verdict: ok
import std.raw
import std.vm

// x86-64 machine code for a function that returns n: mov eax, n; ret.
WriteReturn(w: mut []u8, at: int, n: u8) {
    code: [6]u8 = [0xB8, n, 0, 0, 0, 0xC3]
    (mut w[at..at + 6]).CopyFrom(code[..])
}

export Main(sys: &System): vm.Error|WriteError!void {
    unsafe "each function is written into a committed page and flushed before its call" {
        page := vm.PageSize()
        // Room for 1,024 pages of code, none committed: a JIT's code space.
        var c := try vm.CodeRegion.Reserve(1024 * page)
        onerr c.Release()
        try sys.Print("reserved {n} pages\n", (n: c.Size() / page))
        var next := 0 // the first page not yet used
        for n in [3, 5, 8] {
            try c.Commit(next, page) // one more page, sealed, as the code grows
            var w := try c.Edit()
            WriteReturn(w.Bytes(), next, Trunc[u8](n))
            w.Flush(next, 6)
            w.Done()
            f := raw.FnFromAddr[fn(): u32](c.Entry(next))
            try sys.Print("page {p}: f() = {v}\n", (p: next / page, v: f()))
            next += page
        }
        c.Release()
    }
}
```

```text
$ mk run .
reserved 1024 pages
page 0: f() = 3
page 1: f() = 5
page 2: f() = 8
```

- `CodeRegion.Reserve` commits nothing, so reserving 1,024 pages costs no memory. Each `Commit` adds pages that read as zero.
- A call into a page that is not committed faults, as a fault in a code region.

### Share memory across processes

```mk
// verdict: ok
import std.vm

export Main(sys: &System): vm.Error|WriteError!void {
    unsafe "shared region is owned cleanly until Release and accessed only via VolatileSlice" {
        var r := try vm.SharedRegion.New(vm.PageSize())
        defer r.Release()
        v := r.View()
        msg := "tear-safe ipc".AsBytes()
        v.CopyOut(64, msg)
        sub := v.Slice(64, msg.Len())
        var out: [13]u8 = [0; 13]
        sub.CopyIn(0, mut out[..])
        try sys.Print("len={n}\n", (n: sub.Len()))
    }
}
```

## API

<!-- api:begin -->
Stability: Stable.

### `CodeRegion`

```
export linear struct CodeRegion
```

Memory for generated machine code, enforcing W^X on every target: no page
is writable and executable at once. To emit or patch code, call Edit or
EditRange to open a linear CodeWriter, write through CodeWriter.Bytes,
flush the instruction cache with CodeWriter.Flush, close the window with
CodeWriter.Done, register optional unwind data with RegisterUnwind, and run
at Entry. To let several tasks emit code at once while others run it,
Split hands out CodeSlices, linear handles on disjoint page ranges.

On Windows it is a pagefile-backed section mapped twice (a read-write
view that is never executable, and a read-execute view that is never
writable, untouched throughout, so Edit, EditRange and Done require zero
VirtualProtect system calls); on Linux a memfd mapped twice the same way
(zero mprotect system calls on Edit/EditRange/Done); on arm64 macOS a
MAP_JIT mapping whose write-vs-execute mode switches per thread through
pthread_jit_write_protect_np when the host supports it, falling back to a
private anonymous mapping toggled between read-write during Edit and
read-execute outside it via mprotect (as on x86_64 macOS) when it does not.

A region from New is committed whole; one from Reserve or ReserveAligned
has no page committed until Commit takes it, and Decommit gives pages
back. Linear: end it with Release.

Send and Share: a task may own it, edit it and release it, and several
tasks may run its code through a & while none edits. A CodeWriter is
neither, so it stays on the task that opened it.

### `CodeRegion.Commit`

```
export CodeRegion.Commit(mut self, offset: int, len: int): Error!void
```

- Errors: Error (OutOfMemory, Misaligned, Os(code: i64), Unsupported)

Commits [offset, offset + len). Its pages not yet committed read as zero
and become sealed (non-writable until Edit) and executable at Entry.
Pages already committed keep their contents and protection. On a region
from New, whose pages are all committed until Decommit, it only checks
the range. Taking mut self prevents Commit from racing with Edit, Entry
or a live CodeSlice.

Fails with Misaligned for a range that is not whole pages inside the
region, and Os when the OS refuses; the runs committed before it stay
committed. O(len / (64 pages)) bitmap words, plus one system call per
run of uncommitted pages (two on Linux; on Windows two per run of pages
in one OS state, plus one, and the pages Decommit took are zeroed:
O(len) for those); allocates nothing.

### `CodeRegion.Decommit`

```
export CodeRegion.Decommit(mut self, offset: int, len: int): Error!void
```

- Errors: Error (OutOfMemory, Misaligned, Os(code: i64), Unsupported)

Decommits [offset, offset + len): its committed pages lose their
contents and all access, so a read, write or call into one faults (as a
fault in a code region) until Commit takes it again, when it reads as
zero. Pages not committed are left alone. On Linux and macOS the pages'
memory is given back; on Windows a section's page cannot be decommitted
on its own, so Decommit takes away access and marks the page's contents
unwanted (MEM_RESET: the OS may drop it from memory without writing it
to the paging file), and the page keeps its commit charge until Release;
Commit zeroes it when it takes it back. Decommit touches no page. Code a
task still runs there faults: the fn values made from Entry into the
range are dead.

Fails with Misaligned for a range that is not whole pages inside the
region, and Os when the OS refuses; the runs decommitted before it stay
decommitted. O(len / (64 pages)) bitmap words, plus three system calls
per run of committed pages; allocates nothing.

### `CodeRegion.Edit`

```
export CodeRegion.Edit(mut self): Error!CodeWriter from self
```

- Flows: The result borrows from self.
- Errors: Error (OutOfMemory, Misaligned, Os(code: i64), Unsupported)

Opens an exclusive write window into the region, returning a linear
CodeWriter borrowing self. On Windows and Linux no protection system call
is made: the separate writable view stays read-write (never executable)
while the executable view stays read-execute (never writable), and the
linear writer enforces exclusive write access; on arm64 macOS with
per-thread JIT write protection the calling thread switches to JIT write
mode (pthread_jit_write_protect_np(0)) while other threads remain in
execute mode; on x86_64 macOS and arm64 macOS fallback every committed page
switches from read-execute to read-write.

Fails with Os when the OS refuses; any pages already made writable before
the refusal are sealed again as far as the OS allows. O(1) on Windows,
Linux, and arm64 macOS with MAP_JIT; on x86_64 macOS and arm64 macOS
fallback O(Size / (64 pages)) bitmap words plus one system call per run of
committed pages; allocates nothing.

### `CodeRegion.EditRange`

```
export CodeRegion.EditRange(mut self, offset: int, len: int): Error!CodeWriter from self
```

- Flows: The result borrows from self.
- Errors: Error (OutOfMemory, Misaligned, Os(code: i64), Unsupported)

Opens an exclusive write window covering only `[offset, offset + len)`,
returning a linear CodeWriter borrowing self. Both offset and len must be
whole multiples of PageSize() within `[0, Size()]`, and every page in
`[offset, offset + len)` must already be committed. `len == 0` at a valid
page-aligned offset is a clean no-op that touches no page protections.

Unlike Edit, only the pages in `[offset, offset + len)` become writable on
targets with per-page mappings, and Done seals only that range;
`CodeWriter.Bytes()` returns a `len`-byte slice whose index 0 maps to
`offset` in the region, and `CodeWriter.Flush(rel_off, rel_len)` flushes
relative to `offset`. On arm64 macOS with per-thread MAP_JIT write
protection, JIT write mode is still per calling thread.

Fails with Misaligned when offset or len is negative, not a multiple of
PageSize(), or outside the region; fails with Os(487) when any page in
`[offset, offset + len)` is uncommitted; fails with Os when the OS
refuses protection. O(len / (64 pages)) bitmap words and O(1) system
calls; allocates nothing.

### `CodeRegion.Entry`

```
export CodeRegion.Entry(&self, offset: int): uint
```

The executable address of the byte at offset, to pass to
raw.FnFromAddr, which makes the fn value. An offset outside
[0, Size()) panics with the bounds code (2). O(1); allocates nothing.

### `CodeRegion.New`

```
export CodeRegion.New(size: int): Error!CodeRegion
```

- Errors: Error (OutOfMemory, Misaligned, Os(code: i64), Unsupported)

A code region of size bytes, rounded up to whole pages, committed whole
and executable at Entry.

Fails with Misaligned for a size that is not positive, Os when the OS
refuses (Os(38), ENOSYS, on x86_64-nutshell), and OutOfMemory if its
bitmaps (two bits per page rounded up to a page) or the dynamic region
table cannot commit an additional backing page. O(Size / (64 pages))
bitmap words and O(1) system calls; allocates nothing on the heap.

### `CodeRegion.RegisterUnwind`

```
export CodeRegion.RegisterUnwind(mut self, offset: int, len: int): Error!void
```

- Errors: Error (OutOfMemory, Misaligned, Os(code: i64), Unsupported)

Registers unwind metadata in `[offset, offset + len)` of self's executable
view for runtime stack unwinding, panics and hardware fault backtraces.

Format by target:
- Windows (`x86_64-windows`): `.pdata` `RUNTIME_FUNCTION` entries (12
  bytes each, RVA relative to `Entry(0)` via `RtlAddFunctionTable`).
  `len` must be a positive multiple of 12 bytes.
- Linux and macOS (`x86_64` and `aarch64`): DWARF `.eh_frame` records
  (`len > 0`; a trailing 4-byte zero CIE length is recommended on dynamic
  Linux builds for `libgcc_s`). Registers with Mk's in-process unwinder
  and calls `__register_frame` when dynamically available.

Fails with Misaligned if offset or len is negative, not 4-byte aligned on
offset, out of bounds, len <= 0 (or not a multiple of 12 on Windows);
Os(487) if any page in `[offset, offset + len)` is uncommitted;
OutOfMemory if unwind tracking allocation fails; Os or Unsupported if OS
registration fails. Callable only in unsafe (E1101).

### `CodeRegion.Release`

```
export CodeRegion.Release(self)
```

Unregisters any unwind metadata, removes the region from the fault path's
table, unmaps the region's view(s), and gives back its bitmaps. O(1)
system calls plus unwind cleanup; allocates nothing.

### `CodeRegion.Reserve`

```
export CodeRegion.Reserve(size: int): Error!CodeRegion
```

- Errors: Error (OutOfMemory, Misaligned, Os(code: i64), Unsupported)

A code region of size bytes, rounded up to whole pages, reserved with
no page committed. A page can be written (inside Edit) and run only once
Commit takes it. A write to a page not committed faults, and so does a
read or call into one (a call into one faults as a fault in a code
region, which goes to runtime.AddFaultFilter's filters). On Windows it is
a section made SEC_RESERVE; on Linux a memfd with both views mapped with
no access; on macOS a mapping with PROT_NONE (MAP_JIT on arm64).

Fails as New does. O(1) system calls; allocates nothing on the heap.

### `CodeRegion.ReserveAligned`

```
export CodeRegion.ReserveAligned(size: int, align: int): Error!CodeRegion
```

- Errors: Error (OutOfMemory, Misaligned, Os(code: i64), Unsupported)

A code region as Reserve makes, whose executable view starts at a
multiple of align, so Entry(0) % align == 0: a JIT can find a code
address's region by masking, or place code within a branch's reach of an
aligned base. align is a power of two; an align below a page acts as a
page. An align past the page size (past 64 KiB on Windows) reserves
align more bytes of address space, never committed, for the life of the
region.

Fails with Misaligned for a size that is not positive or an align that
is not a positive power of two, OutOfMemory when size and align together
pass 2^62, and as New does. O(1) system calls; allocates nothing on the
heap.

### `CodeRegion.Size`

```
export CodeRegion.Size(&self): int
```

The region's size in bytes, a whole number of pages. O(1); allocates
nothing.

### `CodeRegion.Split`

```
export CodeRegion.Split(&self, offset: int, len: int): Error!CodeSlice from self
```

- Flows: The result borrows from self.
- Errors: Error (OutOfMemory, Misaligned, Os(code: i64), Unsupported)

Claims [offset, offset + len), whole pages inside the region, as a
CodeSlice. The pages keep their contents and commit state.

Fails with Misaligned for a range that is not whole pages inside the
region or is empty, and with Os(170) (Windows' ERROR_BUSY, the same code
on every target) when a live CodeSlice holds a page of the range; then
no page is claimed. O(len / (64 pages)) atomic bitmap words; no system
call; allocates nothing.

### `CodeRegion.UnregisterUnwind`

```
export CodeRegion.UnregisterUnwind(mut self)
```

Unregisters all unwind tables registered on self by RegisterUnwind.
Safe when nothing is registered; Release also unregisters automatically.
Callable only in unsafe (E1101).

### `CodeSlice`

```
export linear view struct CodeSlice
```

A claim on whole pages of a CodeRegion, made by CodeRegion.Split: only
its holder commits, decommits and writes those pages, and no other
CodeSlice holds any of them, so two tasks that each hold a slice emit
code at once without excluding each other, while any task runs code
anywhere in the region through Entry.

Linear: end it with Done, which gives its pages back to the region. It
borrows the region shared while live, so the region's Edit, Commit,
Decommit and Release wait for every slice to end. Send and Share: a
slice may go to the task that compiles into it, and tasks may read its
Entry through a &. Offsets its methods take are relative to the slice.

### `CodeSlice.Commit`

```
export CodeSlice.Commit(mut self, offset: int, len: int): Error!void
```

- Errors: Error (OutOfMemory, Misaligned, Os(code: i64), Unsupported)

Commits [offset, offset + len) of the slice, as CodeRegion.Commit does,
while tasks run code in other pages of the region.

Fails with Misaligned for a range that is not whole pages inside the
slice, and Os when the OS refuses; the runs committed before it stay
committed. O(len / (64 pages)) bitmap words, plus one system call per
run of uncommitted pages (two on Linux; on Windows two per run of pages
in one OS state, plus one, and the pages Decommit took are zeroed:
O(len) for those); allocates nothing.

### `CodeSlice.Decommit`

```
export CodeSlice.Decommit(mut self, offset: int, len: int): Error!void
```

- Errors: Error (OutOfMemory, Misaligned, Os(code: i64), Unsupported)

Decommits [offset, offset + len) of the slice, as CodeRegion.Decommit
does: the pages lose their contents and all access until Commit takes
them again.

Fails with Misaligned for a range that is not whole pages inside the
slice, and Os when the OS refuses. O(len / (64 pages)) bitmap words,
plus three system calls per run of committed pages; touches no page and
allocates nothing.

### `CodeSlice.Done`

```
export CodeSlice.Done(self)
```

Ends the slice: its pages go back to the region, keeping their contents
and commit state, and a later Split may claim them. O(len / (64 pages))
atomic bitmap words; allocates nothing.

### `CodeSlice.Edit`

```
export CodeSlice.Edit(mut self): Error!CodeWriter from self
```

- Flows: The result borrows from self.
- Errors: Error (OutOfMemory, Misaligned, Os(code: i64), Unsupported)

Opens an exclusive write window over the whole slice, as
CodeRegion.Edit does over a region: Bytes is the slice's len bytes,
index 0 at the slice's first byte, and Flush takes offsets in the
slice. A write to a page not committed faults. On x86_64 macOS and the
arm64 mprotect fallback only the slice's committed pages become
writable, and stop being executable, until Done.

Fails with Os when the OS refuses. O(1) on Windows, Linux and arm64 macOS
with MAP_JIT; elsewhere O(len / (64 pages)) bitmap words plus one system
call per run of committed pages; allocates nothing.

### `CodeSlice.EditRange`

```
export CodeSlice.EditRange(mut self, offset: int, len: int): Error!CodeWriter from self
```

- Flows: The result borrows from self.
- Errors: Error (OutOfMemory, Misaligned, Os(code: i64), Unsupported)

Opens an exclusive write window over [offset, offset + len) of the
slice, as CodeRegion.EditRange does: every page of it committed, len 0 a
window that touches nothing.

Fails with Misaligned for a range that is not whole pages inside the
slice, Os(487) when a page of it is not committed, and Os when the OS
refuses. O(len / (64 pages)) bitmap words and O(1) system calls;
allocates nothing.

### `CodeSlice.Entry`

```
export CodeSlice.Entry(&self, offset: int): uint
```

The executable address of the byte at offset in the slice, as
CodeRegion.Entry gives it for the slice's offset in the region plus
offset. An offset outside the slice's len bytes panics with the bounds
code (2). O(1); allocates nothing.

### `CodeWriter`

```
export linear view struct CodeWriter
```

An open exclusive write window into a CodeRegion or a CodeSlice, returned
by Edit or EditRange. It borrows the region or slice mutably while live,
so no concurrent Edit, Commit, Decommit, Entry or Release can touch it
until Done closes the window. Write code through Bytes, flush the
instruction cache with Flush, and end the window with Done.

Linear: every path must close it with Done (use `defer w.Done()`). Do not
hold a CodeWriter across an Io wait or task suspension: on arm64 macOS
JIT write protection belongs to the calling OS thread, so resuming on
another carrier would leave the original carrier write-enabled. For the
same reason it is neither Send nor Share (its raw pointers to the views
assert nothing), so it never passes to another task. The checker lets
its Bytes go to a task, but the scope's join, a wait, then comes before
Done, and on arm64 macOS with MAP_JIT a write from a thread other than
the one that opened the window faults: write them on this task.

### `CodeWriter.Bytes`

```
export CodeWriter.Bytes(mut self): mut []u8 from self
```

- Flows: The result borrows from self.

The window's writable bytes while this CodeWriter lives. What they hold
is seen through the executable view after Flush and Done. A write to a
page that is not committed faults. O(1); allocates nothing.

### `CodeWriter.Done`

```
export CodeWriter.Done(self)
```

Closes the write window: zero system calls on Windows and Linux dual-mapped
regions; on x86_64 macOS and arm64 macOS fallback the affected committed
pages return to read-execute; on arm64 macOS with MAP_JIT the calling
thread's JIT write protection is re-enabled (pthread_jit_write_protect_np(1)
when no nested window remains).

Infallible so `defer w.Done()` works on every path; if the OS refuses a
page protection change, Done still attempts every remaining committed
run. O(1) on Windows, Linux, and arm64 macOS with MAP_JIT; on x86_64 macOS
and arm64 macOS fallback O(window / (64 pages)) bitmap words for Edit or
O(1) system call for EditRange; allocates nothing.

### `CodeWriter.Flush`

```
export CodeWriter.Flush(&self, offset: int, len: int)
```

Makes the bytes written at [offset, offset + len) visible to execution:
FlushInstructionCache on Windows, sys_icache_invalidate on arm64 macOS,
data-cache clean and instruction-cache invalidate on arm64 Linux, and a
fence on x86_64 Linux and macOS, whose caches are coherent. Call it after
writing code and before Done. Offset is relative to the window (to the
edited range for EditRange, to the slice for a CodeSlice's Edit). A
range outside the writer window is clipped to it; on arm64 only
committed pages may be flushed. O(len / cache line) on arm64, O(1) on
x86_64; allocates nothing.

### `Error`

```
export open type Error = OutOfMemory | Misaligned | Unsupported | Os
```

Every way a std.vm operation fails.

### `Misaligned`

```
export error Misaligned
```

An offset, length or size is not a whole number of pages, or is
outside the region.

### `Os`

```
export error Os(code: i64)
```

The OS refused, with its code (GetLastError on Windows, errno on Linux
and macOS).

### `PageInfo`

```
export struct PageInfo
```

Snapshot of a single virtual-memory page's OS state and protection.

Fields:

- `ok: bool`: True when the OS query succeeded.
- `reserved: bool`: True when the page is reserved without commit backing (`MEM_RESERVE` / `PROT_NONE`).
- `committed: bool`: True when the page is committed (`MEM_COMMIT` / accessible mapping).
- `prot: Prot`: Normalized protection (`Prot.None`, `Prot.Read`, or `Prot.ReadWrite`).
- `other_prot: bool`: True when the OS reported a protection outside `None`/`Read`/`ReadWrite` (such as executable or guard bits).
- `executable: bool`: True when the page is committed and executable.

### `PageSize`

```
export PageSize(): int
```

The OS's page size in bytes. Every offset and length a Region takes is
a multiple of it. O(1); allocates nothing.

### `Prot`

```
export enum Prot
```

A page protection for Region.Protect. There is no executable value: no
page is both writable and executable (W^X), and code runs only from a
CodeRegion's executable view.

Variants:

- `None`: No access.
- `Read`: Read only.
- `ReadWrite`: Read and write.

### `QueryPage`

```
export QueryPage(addr: uint): PageInfo
```

Queries the OS reservation/commit state and protection of the virtual page
holding `addr` without dereferencing `addr`.

### `QuerySupported`

```
export QuerySupported(): bool
```

Reports whether `QueryPage` is supported on this target (true on Windows
and Linux, false on macOS and Nutshell).

### `Region`

```
export linear struct Region
```

Reserved address space: size bytes from Base, with no access until
Commit. It is linear: end it with Release, which gives back the whole
range. Send and Share, derived from its fields: the reservation is the
process's, its commit bitmap is read and written atomically, and two
tasks that commit, decommit or protect overlapping ranges at once exclude
each other themselves.

### `Region.AsSharedBytes`

```
export Region.AsSharedBytes(&self, offset: int, len: int): atomic.SharedBytes from self
```

- Flows: The result borrows from self.

Returns a bounded atomic `SharedBytes` view over `[offset, offset + len)`
borrowing `self`. Panics with bounds code 2 when `[offset, offset + len)`
falls outside `self`. Safe: accessing uncommitted or `Prot.None` pages
traps deterministically and the borrow prevents use after `Release`.

### `Region.Base`

```
export Region.Base(&self): uint
```

The first address of the region, which a program reads and writes
through once it has committed pages. O(1); allocates nothing.

### `Region.Commit`

```
export Region.Commit(&self, offset: int, len: int): Error!void
```

- Errors: Error (OutOfMemory, Misaligned, Os(code: i64), Unsupported)

Commits [offset, offset + len). Its uncommitted pages become read-write
and read as zero, charged against the OS's commit limit. Pages already
committed keep their contents and protection, on every target.
Concurrent calls on overlapping ranges are the caller's to exclude.

Fails with OutOfMemory when the OS refuses the charge, and the runs of
pages committed before it stay committed; with Misaligned for a range
that is not whole pages inside the region. O(len / (64 pages)) bitmap
words, plus one system call per run of uncommitted pages; allocates
nothing.

### `Region.Decommit`

```
export Region.Decommit(&self, offset: int, len: int)
```

Drops the contents and the commit charge of [offset, offset + len). The
address space stays reserved, with no access. A range that is not whole
pages inside the region panics with the bounds code (2). One system
call, plus one bitmap read-modify-write per 64 pages; allocates
nothing. O(len / (64 pages)).

### `Region.Protect`

```
export Region.Protect(&self, offset: int, len: int, p: Prot): Error!void
```

- Errors: Error (OutOfMemory, Misaligned, Os(code: i64), Unsupported)

Sets the protection of the committed pages [offset, offset + len) to
None (any access faults), Read or ReadWrite; never executable.

Fails with Os(487) when a page in the range is not committed, on every
target: 487 is Windows' ERROR_INVALID_ADDRESS, and std gives the same
code on Linux. Fails with Misaligned for a range that is not whole
pages inside the region. One bitmap load per 64 pages and one system
call; allocates nothing. O(len / (64 pages)).

### `Region.QueryPage`

```
export Region.QueryPage(&self, offset: int): PageInfo
```

Queries the OS reservation/commit state and protection of the page at
`offset` inside `self`. Returns `ok: false` when `offset` is out of range
or the target does not support page queries.

### `Region.Release`

```
export Region.Release(self)
```

Gives back the whole reservation, committed pages included, and its commit
bitmap reservations. O(1) system calls; allocates nothing.

### `Region.Size`

```
export Region.Size(&self): int
```

The region's size in bytes, a whole number of pages. O(1); allocates
nothing.

### `Reserve`

```
export Reserve(size: int, align: int): Error!Region
```

- Errors: Error (OutOfMemory, Misaligned, Os(code: i64), Unsupported)

Reserves size bytes of address space, a whole number of pages, at an
address that is a multiple of align. align is a power of two; an align
below a page acts as a page. No page is committed: on Linux the
reservation is MAP_NORESERVE, so a large reservation (1 TiB) costs no
commit charge.

The Region tracks committed pages in a bitmap (one bit per page, rounded up
to whole pages). Regions over one bitmap page (> 128 MiB at 4 KiB pages)
use a two-level sparse bitmap whose pages are committed on demand, costing
a single committed directory page even for 1 TiB reservations.

Fails with Misaligned for a size or align of the wrong form, and
OutOfMemory when the OS has no such range. O(1) system calls; allocates
nothing on the heap.

### `SharedRegion`

```
export linear struct SharedRegion
```

A cross-process shared-memory mapping whose backing object stays open until
`Release`. Linear: every path must end in `Release`. Peer memory is exposed
exclusively through `View()` as a tear-safe `VolatileSlice`.

### `SharedRegion.AsFile`

```
export SharedRegion.AsFile(&self): Error!fs.File
```

- Errors: Error (OutOfMemory, Misaligned, Os(code: i64), Unsupported)

Duplicates this region's descriptor into an `fs.File` suitable for
`net.Stream.SendHandles` or `proc.Command.handles` on Linux and macOS.
Fails with `Unsupported` on Windows and Nutshell. Callable only in `unsafe`
(E1101).

### `SharedRegion.AsSharedBytes`

```
export SharedRegion.AsSharedBytes(&self): atomic.SharedBytes from self
```

- Flows: The result borrows from self.

Returns an atomic `SharedBytes` view borrowing `self` over the entire
shared region for tear-free mixed-width atomic reads and writes.

### `SharedRegion.CreateFile`

```
export SharedRegion.CreateFile(io: Io, path: str, size: int): Error!SharedRegion
```

- Errors: Error (OutOfMemory, Misaligned, Os(code: i64), Unsupported)

Creates or truncates the file at `path` to `size` bytes (a positive byte
length) and maps it read-write shared (`MAP_SHARED` on Unix,
`CreateFileMappingW` + `MapViewOfFile` on Windows). Useful for crash
records and persistent shared mappings. Requires an `Io` capability for
filesystem mutation and is callable only in `unsafe` (E1101) because
external truncation of the backing file can raise SIGBUS on mapped loads.
Linear: end with `Release`.

### `SharedRegion.FromFile`

```
export SharedRegion.FromFile(f: &fs.File): Error!SharedRegion
```

- Errors: Error (OutOfMemory, Misaligned, Os(code: i64), Unsupported)

Maps the shared-memory descriptor behind a borrowed `fs.File` (such as one
received from `Stream.RecvHandles` or `proc.Inherited` on Linux or macOS),
duplicating the descriptor cleanly so the caller still owns and closes `f`.
Fails with `Unsupported` on Windows and Nutshell. Callable only in `unsafe`
(E1101).

### `SharedRegion.FromHandle`

```
export SharedRegion.FromHandle(handle: uint): Error!SharedRegion
```

- Errors: Error (OutOfMemory, Misaligned, Os(code: i64), Unsupported)

Adopts an OS shared-memory handle (`memfd` or `shm` descriptor on Unix,
section `HANDLE` on Windows) into a `SharedRegion`, verifying shrink seals on
Linux before mapping. On success `SharedRegion` owns `handle` and closes it
on `Release`; on failure `handle` remains with the caller. Callable only in
`unsafe` (E1101).

### `SharedRegion.Handle`

```
export SharedRegion.Handle(&self): uint
```

Returns the underlying OS handle (`memfd` / `shm` descriptor on Unix, section
`HANDLE` on Windows) while `SharedRegion` retains ownership until `Release`.
Callable only in `unsafe` (E1101).

### `SharedRegion.New`

```
export SharedRegion.New(size: int): Error!SharedRegion
```

- Errors: Error (OutOfMemory, Misaligned, Os(code: i64), Unsupported)

Creates a new shared-memory region of `size` bytes (a positive multiple of
`PageSize()`): sealed against shrinking (`F_SEAL_SHRINK`) via `memfd_create`
on Linux, a pagefile section via `CreateFileMappingW` on Windows, or an
immediately unlinked POSIX `shm_open` region on macOS.
Fails with `Misaligned`, `OutOfMemory`, `Unsupported`, or `Os`. Callable only
in `unsafe` (E1101).

### `SharedRegion.Release`

```
export SharedRegion.Release(self)
```

Unmaps the shared memory view and closes its OS handle. O(1) system calls;
allocates nothing. Callable only in `unsafe` (E1101).

### `SharedRegion.Size`

```
export SharedRegion.Size(&self): int
```

Returns the mapped byte size of the region. Callable only in `unsafe` (E1101).

### `SharedRegion.View`

```
export SharedRegion.View(&self): VolatileSlice from self
```

- Flows: The result borrows from self.

Returns a `VolatileSlice` borrowing `self` over the entire shared region.
Peer memory is never materialized as an Mk slice.

### `Unsupported`

```
export error Unsupported
```

This target cannot do it.

### `VolatileSlice`

```
export plain view struct VolatileSlice
```

A bounded, tear-safe view over untrusted shared memory pages.

Peer memory is never exposed as a normal `&[u8]` or `mut []u8` slice;
transfers go only through `CopyIn` and `CopyOut` over `raw.AtomicCopy`.

### `VolatileSlice.CopyIn`

```
export VolatileSlice.CopyIn(&self, offset: int, dst: mut []u8)
```

Copies `dst.Len()` bytes from `self` starting at `offset` into `dst` using
tear-safe relaxed atomic accesses (`raw.AtomicCopy`). Panics with bounds code
2 if `[offset, offset + dst.Len())` falls outside `self`. Callable only in
`unsafe` (E1101).

### `VolatileSlice.CopyOut`

```
export VolatileSlice.CopyOut(&self, offset: int, src: []u8)
```

Copies `src.Len()` bytes from `src` into `self` starting at `offset` using
tear-safe relaxed atomic accesses (`raw.AtomicCopy`). Panics with bounds code
2 if `[offset, offset + src.Len())` falls outside `self`. Callable only in
`unsafe` (E1101).

### `VolatileSlice.Len`

```
export nosuspend noalloc VolatileSlice.Len(&self): int
```

Returns the byte length of this volatile view. O(1); allocates nothing.

### `VolatileSlice.Slice`

```
export VolatileSlice.Slice(&self, offset: int, len: int): VolatileSlice from self
```

- Flows: The result borrows from self.

Returns a bounded subview covering `[offset, offset + len)`, borrowing
from `self`. Panics with bounds code 2 if the range falls outside `self`.
Callable only in `unsafe` (E1101).

<!-- api:end -->
