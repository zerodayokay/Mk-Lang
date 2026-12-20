# Wordlab

Wordlab replays a register trace and checks the result after every instruction. It can also partition a sum across workers, estimate cache misses and rebase a cursor. Run the commands below from this folder.

## Look up instructions

```sh
mk run -- schema plain
mk run -- schema ansi cas
mk run -- schema mk cpu-alu
```

`plain` prints the syntax of each operation and three runnable traces.
Pass one operation for a shorter answer. `ansi` adds bold headings even
when redirected. `mk` emits Mk constants with a common prefix. The default
is `Op`, so the ninth instruction becomes `export const OpCas = 8`. A custom
prefix such as `cpu-alu` produces `CpuAluCas`. The input has a 40-byte
limit, cannot be a keyword and must begin with a letter after conversion
to PascalCase. The numbers follow the current enum order.

The parser and both renderers use the same operation names. The generator
in `src/guide` reads the enum documentation, the register view and
`data/examples.txt`. It seals the private lookup function, which accounts
for its entry in `unsafe_modules`. Development builds reject examples
longer than 80 bytes. The manual tests also parse and execute each sample.

## Replay a trace

```sh
mk run -- run 8 local "set 254 add 1 copy 3 at 3 cas 255 0 sub 1"
```

```text
steps 6 observed 509 matched 1 missed 0
bank 255 0 0 255 0 0 0 0
```

Choose a width of 8, 16, 32 or 64 bits. The eight unsigned registers start at zero. Register zero is active. Each operand is an unsigned decimal of at most 20 digits and must fit the width. The parser rejects the entire trace on a bad operand or after 4,096 instructions. The program never interprets its input as native instructions.

| Instruction | Effect |
|---|---|
| `at N`, `copy N` | Select register N or copy the active word to N. Only `at` moves the cursor. |
| `set V`, `fill V` | Store V in the active register or in all eight. |
| `swap V`, `add V`, `sub V` | Replace the active word or add or subtract modulo the word size. |
| `and V`, `or V`, `xor V` | Combine the active word with V bit by bit. |
| `cas V NEW` | Replace only if the active word equals V. Count matches and misses separately. |

The observed sum adds the original word returned by swap, arithmetic, bit operations and both outcomes of compare-exchange, modulo 2⁶⁴. Each step checks these results and every register against a scalar model. A queue holds at most 4,096 steps and is drained on parse failure.

| Storage | Readback check |
|---|---|
| `local` | An aligned array and a separate eight-byte atomic mailbox. |
| `region` | A page between uncommitted neighbors. Freeze it for readback and decommit it afterwards. |
| `shared` | A copy made through a volatile view of the same page. |
| `mirror` | An independently owned view of the same object. Linux checks the publisher’s thread ID through a private eventfd, verifies a single read clears readiness, checks the descriptor seal and header and reads a file-backed view. Windows uses a duplicate of the local section handle. |
| `pipe`, `push` | On Windows, request a page from a second endpoint in this process. Check both process IDs before transferring the section. The owner-restricted `push` receiver opts in to receiving a duplicate directly. Both modes close the private pipe before reading the registers through the new view. |
| `file` | A page in a newly created temporary directory. A bounded read into an eight-byte aligned buffer checks the hardware counter sample, monotonic stamp, producer, record and zero padding after unmapping. Short or trailing input fails. The register decoder checks the aligned copy in place. The reader verifies the relative link `latest` before following it. Where Windows refuses link creation it checks that the path is absent and reads the original file. All three entries are removed when present. |

## Compare workers

```sh
mk run -- sum try 110 7 128
```

```text
terms 128 sum 70976
```

`sum BACKEND FIRST STEP COUNT` adds FIRST + i × STEP for i from zero up to COUNT, excluding COUNT. Use at most 65,536 terms. The two partitions cover odd and even positions. The sum wraps modulo 2⁶⁴. Check it against the closed form and check the number of published terms independently.

- `try` uses `runtime.TryThread`. A refusal runs the missing half locally. A successful start always reaches an uncancellable join.
- `thread` requests a pinned carrier through `runtime.Thread`. `channel` uses a dedicated carrier with a one-item channel and a wake signal. Both require the requested resources and can panic on exhaustion.
- `inline` supplies a non-native Io. Its join completes synchronously. The dispatch table and context remain in scope until the work is joined.
- `foreign` starts an OS thread outside the task scheduler. `pool` runs two jobs in sequence through the blocking pool.

A single command owns the process mailbox. It publishes its parameters before starting a worker. No task borrows the caller's input storage. The wait rechecks completion and the joined worker cannot write to the next invocation.

## Check the native host

Run one check per process. Each returns status 0 on success except
`doctor exit`, which deliberately ends its process with status 73.

| Command | What the caller can verify |
|---|---|
| `doctor worker` | Start a fallible pinned worker, register nested stack bounds, check the current task and join. This checks registration while the worker remains on its own stack. The switched-stack tests live in `std/runtime/tests_roots.mk`. |
| `doctor unwind` | Reject a registration after the backing page was decommitted. Release the registration and the private region. |
| `doctor observer` | Install a pass-through observer, call it on a private sample and remove it. The sample uses a copy, and no hardware fault is raised. |
| `doctor report` | Reject an empty dump filename and send a fixed diagnostic record directly to stderr. No dump is saved. |
| `doctor exit` | Send the same notice and exit immediately. Check stderr and the status in the supervisor. The process skips ordinary shutdown, including profile output. |

```sh
mk run -- doctor worker
```

```text
worker joined, task and stack bounds preserved
```

## Inspect a layout

```sh
mk run -- cache sparse 3 "1 2 3 4 3 1 0 7 2"
mk run -- move word 2 100 5 12 18
mk run -- order acquire
mk run -- capacity 1 4096 8
```

```text
hits 2 misses 7 evicted 4 live 3
first 105 cursor 112 last 117 slabs 2
load true store false modify true fence true
```

The first three commands give the output above. Capacity depends on the host. It checks worker count against both processors and active carriers, the requested bytes against the remaining stack, and register count against the machine register set. It reserves no resources.

`cache eager|sparse|aligned SLOTS REQUESTS` maps each key (0 through 254) to its remainder modulo SLOTS (1 through 256). It accepts 1 through 4,096 keys. A directory page and one page per slot store metadata. Each collision decommits the old page. All edit windows and page claims end before release. The planner checks the resulting tags against an independent array. It never calls an entry address.

`move word|typed SLAB DELTA FIRST CURSOR END` translates a half-open window. The cursor must be inside. The printed last offset is inclusive. SLAB is the initial root capacity from 1 through 4,096, or zero for the default. The typed visitor owns only unsigned 64-bit slots. A delta that would overflow any live slot is rejected.

`order` describes the load, store, modify and fence permissions of `unordered`, `relaxed`, `acquire`, `release`, `acqrel` or `seqcst`.

Exit status 2 means invalid input, 3 an inconsistent result and 4 a resource or output failure. Run `mk test --run wordlab` here for all pairs of byte inputs and a series partition check. From the repository root, `go run ./tools/dogfood run -only wordlab` checks the command cases.

## Section 18 lines

```text
Arena.SliceAligned[T](&self, n: int, align: int): OutOfMemory!mut []T
Reader.ReadAll(mut self, buf: mut []u8): ReadError!int
System.Stdout(&self): Writer
str.Trim(self): str
str.Lines(self): Lines
Lines.Next(mut self): ?str from self.text
Writer.Str(mut self, s: str): WriteError!void
// prelude
struct System {
System.Print[A: Fields[Format] + Plain](&self, const f: str, args: A): WriteError!void
System.PrintErr[A: Fields[Format] + Plain](&self, const f: str, args: A): WriteError!void
nosuspend noalloc noblock nopanic nocallback nocollect str.Len(self): int
nosuspend noalloc noblock nopanic nocallback nocollect str.AsBytes(self): []u8
str.Words(self): Words
str.From(bytes: []u8): Utf8Error!str
Words.Next(mut self): ?str from self.text
nosuspend noalloc noblock nopanic nocallback nocollect Slice[T].Len(&self): int
Arena.New(h: &Heap): OutOfMemory!Arena
Arena.Fmt[A: Fields[Format] + Plain](&self, const f: str, args: A): OutOfMemory!str from self
Arena.Free(self) ends self
Heap.Alloc(&self): &Alloc
interface Slice[T] {
Io.Scope(self): Scope
Io.NoCancel(self): Io
Io.Random(self, buf: mut []u8): Canceled!void
struct TargetInfo {
enum Os {

// std.fs
fs.Open(io: Io, p: str): fs.Error!File
File.Reader(mut self, io: Io, buf: mut []u8): Reader from self, buf
File.Close(self, io: Io): fs.Error!void
fs.Symlink(io: Io, target: str, link: str): fs.Error!void
fs.ReadLink(a: &Arena, io: Io, p: str): fs.Error|OutOfMemory!str from a
fs.Remove(io: Io, p: str): fs.Error!void
fs.ReadBytes(a: &Arena, io: Io, p: str): fs.Error|OutOfMemory![]u8 from a
File.Abandon(self)
fs.MakeDir(io: Io, p: str): fs.Error!void
fs.TempDir(a: &Arena, io: Io): fs.Error|OutOfMemory!str from a

// std.net
net.ListenWinPipe(io: Io, name: str): net.Error!WinPipeListener
net.ListenWinPipeWith(io: Io, name: str, sddl: str): net.Error!WinPipeListener
WinPipeListener.Accept(mut self, io: Io): net.Error!WinPipe
WinPipeListener.Close(self)
net.DialWinPipe(io: Io, name: str): net.Error!WinPipe
WinPipe.PeerPid(&self): u32
WinPipe.Read(mut self, io: Io, buf: mut []u8): net.Error!int
WinPipe.WriteAll(&self, io: Io, data: []u8): net.Error!void
WinPipe.SendHandles(&self, io: Io, data: []u8, handles: []uint): net.Error!void
WinPipe.PushHandles(&self, io: Io, data: []u8, handles: []uint): net.Error!void
WinPipe.TrustPushedHandles(mut self)
WinPipe.RecvHandles(mut self, a: &Alloc, io: Io, buf: mut []u8, into: mut HeapList[uint]): net.Error!int
WinPipe.Close(self)
net.WinCurrentPid(): net.Error!u32
net.DuplicateHandle(handle: uint, target_pid: u32): net.Error!uint

// std.sync
linear view struct SpinQueue[T: Send] {
SpinQueue[T].New(h: &Heap): OutOfMemory!SpinQueue[T]
SpinQueue[T].Push(&self, item: T into self): OutOfMemory!void
SpinQueue[T].Pop(&self): ?T
SpinQueue[T].Len(&self): int
SpinQueue[T].IsEmpty(&self): bool
SpinQueue[T].CloseEach(self, const release: fn(T))
SpinQueue[T].Close(self)
Chan[T].New(a: &Alloc, capacity: int): OutOfMemory!Chan[T]
Chan[T].TrySend(&self, x: T into self): Closed!?T
Chan[T].Recv(&self, io: Io): Canceled|Closed!T
Chan[T].Close(&self)
Chan[T].FreeEach(self, a: &Alloc, const release: fn(T))

// std.atomic
Atomic[T].New(x: T): Atomic[T]
Atomic[T].Load(&self, const o: Order): T requires o.CanLoad()
Atomic[T].Store(&self, x: T, const o: Order) requires o.CanStore()
Atomic[T].Wait(&self, io: Io, expected: T): Canceled!void requires SizeOf[T]() == 4
Atomic[T].Wake(&self, all: bool) requires SizeOf[T]() == 4
Atomic128.New(lo: u64, hi: u64): Atomic128
Atomic128.Load(&self, const o: Order): (lo: u64, hi: u64) requires o.CanLoad()
Atomic128.Store(&self, lo: u64, hi: u64, const o: Order) requires o.CanStore()
Atomic128.Swap(&self, lo: u64, hi: u64, const o: Order): (lo: u64, hi: u64) requires o.CanModify()
Atomic128.CompareExchange(&self, old_lo: u64, old_hi: u64, new_lo: u64, new_hi: u64, const success: Order, const failure: Order): (ok: bool, lo: u64, hi: u64) requires success.CanModify() requires failure.CanLoad() && failure.CanModify()
const Relaxed: Order = Order(v: 0)
const Acquire: Order = Order(v: 1)
const Release: Order = Order(v: 2)
const AcqRel: Order = Order(v: 3)
const SeqCst: Order = Order(v: 4)
Order.CanLoad(self): bool
Order.CanStore(self): bool
Order.CanFence(self): bool
Order.CanModify(self): bool
const Unordered: Order = Order(v: 5)
atomic.Pause()
view struct SharedBytes {
SharedBytes.FromMut(buf: mut []u8): SharedBytes from buf
SharedBytes.FromAtomic(buf: []Atomic[u8]): SharedBytes from buf
SharedBytes.Len(&self): int
SharedBytes.Sub(&self, start: int, end: int): SharedBytes from self
SharedBytes.Load8(&self, off: int, const o: Order): u8 requires o.CanLoad()
SharedBytes.Store8(&self, off: int, v: u8, const o: Order) requires o.CanStore()
SharedBytes.Swap8(&self, off: int, v: u8): u8
SharedBytes.FetchAdd8(&self, off: int, v: u8): u8
SharedBytes.FetchSub8(&self, off: int, v: u8): u8
SharedBytes.FetchAnd8(&self, off: int, v: u8): u8
SharedBytes.FetchOr8(&self, off: int, v: u8): u8
SharedBytes.FetchXor8(&self, off: int, v: u8): u8
SharedBytes.CompareExchange8(&self, off: int, expected: u8, replacement: u8): (ok: bool, value: u8)
SharedBytes.Copy8(&self, dst_off: int, src: &SharedBytes, src_off: int, count: int)
SharedBytes.Fill8(&self, dst_off: int, v: u8, count: int)
SharedBytes.Load16(&self, off: int, const o: Order): u16 requires o.CanLoad()
SharedBytes.Store16(&self, off: int, v: u16, const o: Order) requires o.CanStore()
SharedBytes.Swap16(&self, off: int, v: u16): u16
SharedBytes.FetchAdd16(&self, off: int, v: u16): u16
SharedBytes.FetchSub16(&self, off: int, v: u16): u16
SharedBytes.FetchAnd16(&self, off: int, v: u16): u16
SharedBytes.FetchOr16(&self, off: int, v: u16): u16
SharedBytes.FetchXor16(&self, off: int, v: u16): u16
SharedBytes.CompareExchange16(&self, off: int, expected: u16, replacement: u16): (ok: bool, value: u16)
SharedBytes.Copy16(&self, dst_off: int, src: &SharedBytes, src_off: int, count: int)
SharedBytes.Fill16(&self, dst_off: int, v: u16, count: int)
SharedBytes.Load32(&self, off: int, const o: Order): u32 requires o.CanLoad()
SharedBytes.Store32(&self, off: int, v: u32, const o: Order) requires o.CanStore()
SharedBytes.Swap32(&self, off: int, v: u32): u32
SharedBytes.FetchAdd32(&self, off: int, v: u32): u32
SharedBytes.FetchSub32(&self, off: int, v: u32): u32
SharedBytes.FetchAnd32(&self, off: int, v: u32): u32
SharedBytes.FetchOr32(&self, off: int, v: u32): u32
SharedBytes.FetchXor32(&self, off: int, v: u32): u32
SharedBytes.CompareExchange32(&self, off: int, expected: u32, replacement: u32): (ok: bool, value: u32)
SharedBytes.Copy32(&self, dst_off: int, src: &SharedBytes, src_off: int, count: int)
SharedBytes.Fill32(&self, dst_off: int, v: u32, count: int)
SharedBytes.Load64(&self, off: int, const o: Order): u64 requires o.CanLoad()
SharedBytes.Store64(&self, off: int, v: u64, const o: Order) requires o.CanStore()
SharedBytes.Swap64(&self, off: int, v: u64): u64
SharedBytes.FetchAdd64(&self, off: int, v: u64): u64
SharedBytes.FetchSub64(&self, off: int, v: u64): u64
SharedBytes.FetchAnd64(&self, off: int, v: u64): u64
SharedBytes.FetchOr64(&self, off: int, v: u64): u64
SharedBytes.FetchXor64(&self, off: int, v: u64): u64
SharedBytes.CompareExchange64(&self, off: int, expected: u64, replacement: u64): (ok: bool, value: u64)
SharedBytes.Copy64(&self, dst_off: int, src: &SharedBytes, src_off: int, count: int)
SharedBytes.Fill64(&self, dst_off: int, v: u64, count: int)

// std.mem
mem.AsBytes[T](p: &T): []u8 from p

// std.runtime
runtime.EnterExternalStack(lo: uint, hi: uint): ExternalStack
ExternalStack.Leave(self)
runtime.WithExternalStack(lo: uint, hi: uint, const body: fn())
runtime.AddFaultFilter(f: fn(&FaultContext): FaultAction): FilterId
runtime.RemoveFaultFilter(id: FilterId)
runtime.FaultWriteStderr(data: []u8)
runtime.FaultExit(code: u32): never
FaultContext.Kind(&self): FaultKind
FaultContext.Addr(&self): uint
FaultContext.Pc(&self): uint
FaultContext.Sp(&self): uint
FaultContext.Reg(&self, n: int): u64
FaultContext.SetPc(mut self, pc: uint)
FaultContext.SetSp(mut self, sp: uint)
FaultContext.SetReg(mut self, n: int, v: u64)
runtime.WriteDump(path: str): runtime.Error!void
enum FaultKind {
enum FaultAction {
struct PanicInfo {
error Unsupported
error OsError(code: i64)
type Error = Unsupported | OsError
runtime.Ready(io: Io, fd: uint, events: u32): Canceled|runtime.Error!u32
runtime.Processors(): int
runtime.Carriers(): int
runtime.MonotonicNanos(): u64
runtime.ThreadId(): u64
runtime.StackBounds(): (lo: uint, hi: uint)
runtime.StackRemaining(): uint
RootScope.New(): RootScope
RootScope.NewWithSlab(slab_slots: int): RootScope
RootScope.Len(&self): int
RootScope.Slabs(&self): int
RootScope.Push[T: Plain](&self, v: T into self): Root[T] from self requires SizeOf[T]() > 0 && SizeOf[T]() <= 8 && AlignOf[T]() <= 8
RootScope.Visit(&self, const visitor: fn(mut u64))
RootScope.Free(self)
Root[T].Get(&self): T requires SizeOf[T]() > 0 && SizeOf[T]() <= 8 && AlignOf[T]() <= 8
Root[T].Set(&self, v: T into self) requires SizeOf[T]() > 0 && SizeOf[T]() <= 8 && AlignOf[T]() <= 8
Root[T].Pop(self)
linear mut view struct WordRootScope {
linear mut view struct WordRoot {
WordRootScope.New(): WordRootScope
WordRootScope.NewWithSlab(slab_slots: int): WordRootScope
WordRootScope.Len(&self): int
WordRootScope.Slabs(&self): int
WordRootScope.Push(&self, v: u64): WordRoot from self
WordRootScope.Visit(&self, const visitor: fn(mut u64))
WordRootScope.Free(self)
WordRoot.Get(&self): u64
WordRoot.Set(&self, v: u64)
WordRoot.Pop(self)
runtime.Blocking[T: Send](io: Io, state: T, f: fn(T): T): Canceled!T
Stop.Stopped(&self): bool
runtime.BlockingStop[T: Send](io: Io, f: fn(&Stop): T): Canceled!T from io
runtime.YieldIfNeeded(io: Io): Canceled!void
Waker.New(): Waker
Waker.Wait(&self, io: Io): Canceled!void
Waker.Wake(&self)
runtime.RegCount(): int
runtime.ForeignIo(ctx: *u8, table: &IoTable): Foreign
Foreign.Io(&self): Io
Foreign.Release(self)
runtime.ForeignContext(io: Io): *u8
runtime.Dedicated(io: Io): Io
runtime.Thread(io: Io, f: fn(Io)): Joined
error ThreadUnavailable
runtime.TryThread(io: Io, f: fn(Io)): runtime.ThreadUnavailable!Joined
Joined.Join(self, io: Io): Canceled!void
runtime.WithForeignThread[T: Share, C: Plain](arg: &T, ctx: C, foreign_entry: fn(&T), local_body: fn(&T, C)): bool
runtime.TaskIo(): ?Io
runtime.LibraryHeap(): ?&Heap
runtime.Cycles(): u64
runtime.Likely(cond: bool): bool
runtime.Unlikely(cond: bool): bool
runtime.Cold()

// std.vm
CodeRegion.RegisterUnwind(mut self, offset: int, len: int): vm.Error!void
CodeRegion.UnregisterUnwind(mut self)
error Misaligned
error Unsupported
error Os(code: i64)
type Error = OutOfMemory | Misaligned | Unsupported | Os
vm.PageSize(): int
vm.QuerySupported(): bool
vm.QueryPage(addr: uint): PageInfo
vm.Reserve(size: int, align: int): vm.Error!Region
Region.Base(&self): uint
Region.Size(&self): int
Region.Commit(&self, offset: int, len: int): vm.Error!void
Region.Decommit(&self, offset: int, len: int)
Region.Protect(&self, offset: int, len: int, p: Prot): vm.Error!void
Region.AsSharedBytes(&self, offset: int, len: int): atomic.SharedBytes from self
Region.QueryPage(&self, offset: int): PageInfo
Region.Release(self)
CodeRegion.New(size: int): vm.Error!CodeRegion
CodeRegion.Reserve(size: int): vm.Error!CodeRegion
CodeRegion.ReserveAligned(size: int, align: int): vm.Error!CodeRegion
CodeRegion.Size(&self): int
CodeRegion.Entry(&self, offset: int): uint
CodeRegion.Commit(mut self, offset: int, len: int): vm.Error!void
CodeRegion.Decommit(mut self, offset: int, len: int): vm.Error!void
CodeRegion.Edit(mut self): vm.Error!CodeWriter from self
CodeRegion.EditRange(mut self, offset: int, len: int): vm.Error!CodeWriter from self
CodeRegion.Release(self)
CodeRegion.Split(&self, offset: int, len: int): vm.Error!CodeSlice from self
CodeSlice.Entry(&self, offset: int): uint
CodeSlice.Commit(mut self, offset: int, len: int): vm.Error!void
CodeSlice.Decommit(mut self, offset: int, len: int): vm.Error!void
CodeSlice.Edit(mut self): vm.Error!CodeWriter from self
CodeSlice.EditRange(mut self, offset: int, len: int): vm.Error!CodeWriter from self
CodeSlice.Done(self)
CodeWriter.Bytes(mut self): mut []u8 from self
CodeWriter.Flush(&self, offset: int, len: int)
CodeWriter.Done(self)
nosuspend noalloc VolatileSlice.Len(&self): int
VolatileSlice.Slice(&self, offset: int, len: int): VolatileSlice from self
VolatileSlice.CopyIn(&self, offset: int, dst: mut []u8)
VolatileSlice.CopyOut(&self, offset: int, src: []u8)
SharedRegion.New(size: int): vm.Error!SharedRegion
SharedRegion.CreateFile(io: Io, path: str, size: int): vm.Error!SharedRegion
SharedRegion.FromHandle(handle: uint): vm.Error!SharedRegion
SharedRegion.FromFile(f: &fs.File): vm.Error!SharedRegion
SharedRegion.AsFile(&self): vm.Error!fs.File
SharedRegion.Handle(&self): uint
SharedRegion.Size(&self): int
SharedRegion.View(&self): VolatileSlice from self
SharedRegion.AsSharedBytes(&self): atomic.SharedBytes from self
SharedRegion.Release(self)
struct PageInfo {
enum Prot {

// std.linux
linux.Syscall(nr: uint, a0: uint, a1: uint, a2: uint, a3: uint, a4: uint, a5: uint): (r: uint, errno: int)
linux.Syscall0(nr: uint): (r: uint, errno: int)
linux.Syscall5(nr: uint, a0: uint, a1: uint, a2: uint, a3: uint, a4: uint): (r: uint, errno: int)
linux.Syscall1(nr: uint, a0: uint): (r: uint, errno: int)
linux.Syscall2(nr: uint, a0: uint, a1: uint): (r: uint, errno: int)
linux.Syscall3(nr: uint, a0: uint, a1: uint, a2: uint): (r: uint, errno: int)
linux.Syscall4(nr: uint, a0: uint, a1: uint, a2: uint, a3: uint): (r: uint, errno: int)

// std.ascii
nosuspend noalloc ascii.IsAlpha(c: u8): bool

// std.codegen
codegen.Snake(a: &Arena, name: str): OutOfMemory!str from a
codegen.Pascal(a: &Arena, name: str): OutOfMemory!str from a
codegen.IsKeyword(w: str): bool
codegen.SafeIdent(a: &Arena, name: str): OutOfMemory!str from a
codegen.Directive(doc: str, key: str): ?str from doc

// std.dyn
dyn.OfShared(g: mut Gen, i: Type)
SharedRef.Of[T: Share](x: &T): SharedRef from x
SharedRef.Get[T](&self): &T from self
SharedRef.Is[T](&self): bool

// std.term
Style.Format(&self, w: mut Writer): WriteError!void
struct Style {

// std.build
enum ProfileKind {

// std.core
Type.IsMut(&self): bool
Type.ConstArgs(&self): []i64
Type.ArrayLen(&self): int
Type.FnParams(&self): []Param
Type.FnResult(&self): Type
Type.FnError(&self): ?Type
Type.Doc(&self): str
Type.Methods(&self): []Method
Variant.Discr(&self): ?i64
Variant.Doc(&self): str
Method.Doc(&self): str
Method.Flows(&self): []Flow
Method.HasFlows(&self): bool
Flow.Kind(&self): FlowKind
Flow.Param(&self): str
Flow.Path(&self): str
Flow.Field(&self): str
Gen.Seal(mut self)
Gen.Input(&self, path: str): []u8
enum FlowKind {
```
