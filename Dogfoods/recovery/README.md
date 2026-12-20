# Recovery

Run a transfer journal against a private, seeded `std.sim` disk. Each
invocation starts eight accounts at 10,000 credits each. No command opens
a host file. Build with `mk build -o recovery Dogfoods/recovery`.

| Command | Check |
| --- | --- |
| `recovery apply 0:1:50 1:2:5` | Transfer 50 credits from account 0 to 1, then 5 from 1 to 2. Restart, audit and print balances. |
| `recovery follow 0:1:50 1:2:5` | Follow journal notifications on the simulated disk. Replay every complete frame after the last known sequence, then check both ledgers. |
| `recovery workers 17 1024` | Eight producers fill the journal. Check each sequence, all balances and the atomic submission count through a bounded queue. |
| `recovery cancel` | Interrupt a lock, a queue receiver and a semaphore wait at one virtual deadline. Verify each resource remains reusable. |
| `recovery faults` | Inject filesystem failures and check which state survives restart. Check that a failed replacement leaves no temporary names. |
| `recovery sweep 64` | Run each crash seed twice and compare interruption and commit state. Accept 1 to 512 seeds. |
| `recovery tails` | Repair each possible length of a torn final frame and restart again. |
| `recovery damage` | Change each byte of a frame and a snapshot in turn. Check invalid histories, a sparse oversized log and the journal limit. |

Invalid arguments exit 2. An overdraft or self-transfer exits 3. An
unexpected storage error or failed invariant exits 1. Worker seeds range
from 1 to 1,000,000 and rounds from 1 to 1,024.

Two producers can prepare requests at once. Each returns its linear
permit before waiting for space in the three-item queue, even if the
preparation was cancelled. After joining the workers, the writer takes
both permits together without waiting and checks that no third one exists.
The `cancel` case checks that a cancelled two-permit wait leaves the
single available permit reusable.

## Storage and trust

The writer locks the journal, verifies its length, appends a 24-byte
little-endian frame and synchronizes its data before updating balances.
Each frame carries a sequence, the previous checksum and its own CRC32C.
The limit of 8,192 frames bounds storage and recovery work. A 48-byte
checkpoint replaces its predecessor atomically every 64 transfers in
`apply`.

Fast recovery trusts the checkpoint writer. It checks the anchor frame
and replays the suffix, truncating only a short final frame after all
complete records in that suffix validate. An independent audit replays
from the start in batches of 64 frames and checks checkpoint balances
against the corresponding prefix. CRC32C detects accidental corruption.
Anyone able to rewrite the disk can also recompute the checksums.

These runs cover the simulator's restart and durability model. They
make no claims about physical power loss or host filesystem ordering.

## Section 18 lines

```mk
System.Print[A: Fields[Format] + Plain](&self, const f: str, args: A): WriteError!void
System.PrintErr[A: Fields[Format] + Plain](&self, const f: str, args: A): WriteError!void
Path.Str(&self): ?str from self.bytes
Io.Scope(self): Scope
Io.Sleep(self, d: time.Duration): Canceled!void
Scope.Cancel(&self)
Scope.CancelAfter(&self, d: time.Duration)
Scope.Expired(&self): bool
// std.fs. File and Error below are fs.File and fs.Error
fs.Watch(a: &Arena, io: Io, path: str, opts: WatchOptions): fs.Error!Watcher
Watcher.Next(mut self, a: &Arena, io: Io): fs.Error|OutOfMemory!WatchEvent from a
Watcher.Close(self, io: Io)
struct WatchOptions {
enum WatchKind {
struct WatchEvent {
fs.WriteAtomic(a: &Arena, io: Io, path: str, data: []u8): fs.Error|OutOfMemory!void
fs.Open(io: Io, p: str): fs.Error!File
File.ReadAt(&self, io: Io, pos: i64, buf: mut []u8): fs.Error!int
File.WriteAt(&self, io: Io, pos: i64, data: []u8): fs.Error!int
File.WriteAll(mut self, io: Io, data: []u8): fs.Error!void
File.Sync(mut self, io: Io): fs.Error!void
File.SyncData(&self, io: Io): fs.Error!void
File.Abandon(self)
fs.MakeDir(io: Io, p: str): fs.Error!void
Dir.Open(io: Io, p: str): fs.Error!Dir
Dir.Next(mut self, a: &Arena, io: Io): fs.Error|OutOfMemory!?Entry from a
Dir.Close(self)
fs.OpenWith(io: Io, p: str, o: Options): fs.Error!File
File.Seek(mut self, io: Io, pos: i64, from: Whence): fs.Error!i64
File.Size(&self, io: Io): fs.Error!i64
File.Truncate(mut self, io: Io, size: i64): fs.Error!void
File.Lock(&self, io: Io, mode: LockMode): fs.Error!void
File.TryLock(&self, io: Io, mode: LockMode): fs.Error!bool
File.Unlock(&self, io: Io): fs.Error!void
// std.sync. Shared below is sync.Shared
Chan[T].New(a: &Alloc, capacity: int): OutOfMemory!Chan[T]
Chan[T].Send(&self, io: Io, x: T into self): Canceled|Closed!void
Chan[T].Recv(&self, io: Io): Canceled|Closed!T
Chan[T].Close(&self)
Chan[T].Free(self, a: &Alloc)
Semaphore.New(permits: int): Semaphore
Semaphore.AcquirePermit(&self, io: Io, n: int): Canceled!Permit from self
Semaphore.TryAcquirePermit(&self, n: int): ?Permit from self
Permit.Release(self)
// std.atomic
AtomicInt.New(n: i64): AtomicInt
AtomicInt.Add(&self, n: i64): i64
AtomicInt.Load(&self): i64
// std.time. Duration and Instant below are time.Duration and time.Instant
time.Millis(n: i64): Duration
Duration.Nanos(self): i64
time.Now(io: Io): Instant
Instant.Since(self, earlier: Instant): Duration
time.Micros(n: i64): Duration
// std.hash
hash.Crc32c(data: []u8): u32
// std.sim
Sim.New(a: &Arena, seed: u64): OutOfMemory!Sim from a
Sim.Io(&self): Io
Sim.CrashAfterRandomOps(mut self)
Sim.Restart(mut self): Io
Sim.FailNext(mut self, op: Op, f: Fault)
Sim.Free(self)
```
