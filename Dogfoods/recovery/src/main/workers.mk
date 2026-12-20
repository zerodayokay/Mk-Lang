// Why: transaction producers can outpace the writer, or encounter a
// canceled queue, lock wait or admission permit.
// What: RunWorkers, CheckCancellation and their producer and waiter tasks.
// How: eight producers feed a single writer through a bounded channel.
// Check every per-producer serial number and the conservation of credits,
// independent of the order the scheduler picks between producers.

import std.atomic
import std.fs
import std.sim
import std.sync
import std.time

const MaxRounds = MaxFrames / Accounts

struct Request {
    sender: int
    serial: int
}

// Admission covers preparation, including a cancelled sleep. It ends
// before a producer can wait for queue space.
PrepareRequest(io: Io, permits: &sync.Semaphore, sender: int, serial: int): Canceled!Request {
    permit := try permits.AcquirePermit(io, 1)
    defer permit.Release()
    try io.Sleep(time.Micros(i64(sender + 1)))
    return Request(sender, serial)
}

Produce(
    io: Io,
    permits: &sync.Semaphore,
    queue: &Chan[Request],
    submitted: &atomic.AtomicInt,
    sender: int,
    rounds: int,
) {
    for serial in 0..rounds {
        req := PrepareRequest(io, permits, sender, serial) else return
        queue.Send(io, req) else return
        _ = submitted.Add(1)
    }
}

// With all workers joined, both a missing credit and an extra one are errors.
CheckCapacity(permits: &sync.Semaphore, n: int): Mismatch!void {
    all := permits.TryAcquirePermit(n) else fail Mismatch
    defer all.Release()
    if extra := permits.TryAcquirePermit(1) {
        extra.Release()
        fail Mismatch
    }
}

Consume(io: Io, queue: &Chan[Request], rounds: int): StoreError!Ledger {
    var state := Ledger.New()
    var seen: [Accounts]int = [0; Accounts]
    for _ in 0..rounds * Accounts {
        req := queue.Recv(io) else fail Mismatch
        i := req.sender
        if i < 0 || i >= Accounts || seen[i] != req.serial || seen[i] >= rounds {
            fail Mismatch
        }
        seen[i] += 1
        transfer := Transfer(src: i, dst: (i + 1) % Accounts, amount: Cast[u32](i + 1))
        try Commit(io, mut state, transfer)
    }
    // Every producer sends at most 8192 credits, below its 10000
    // opening balance, so no ordering can cause an overdraft.
    for i in 0..Accounts {
        debit := Cast[u32]((i + 1) * rounds)
        credit := Cast[u32](((i + Accounts - 1) % Accounts + 1) * rounds)
        if seen[i] != rounds || state.balances[i] != Opening - debit + credit {
            fail Mismatch
        }
    }
    return state
}

RunWorkers(a: &Arena, world: mut sim.Sim, rounds: int): StoreError!Ledger {
    io := world.Io()
    try Bootstrap(a, io)
    queue := try Chan[Request].New(a.Alloc(), 3)
    defer queue.Free(a.Alloc())
    permits := sync.Semaphore.New(2)
    submitted := atomic.AtomicInt.New(0)
    start := time.Now(io)
    var result := Ledger.New()
    scope sc := io.Scope() {
        for i in 0..Accounts {
            sc.go Produce(io, &permits, &queue, &submitted, i, rounds)
        }
        result = Consume(io, &queue, rounds) else e {
            sc.Cancel()
            fail e
        }
    }
    if time.Now(io).Since(start).Nanos() <= 0 || submitted.Load() != i64(rounds * Accounts) {
        fail Mismatch
    }
    try CheckCapacity(&permits, 2)
    queue.Close()
    try CheckDisk(world.Restart(), result)
    return result
}

WaitAdmission(io: Io, permits: &sync.Semaphore, canceled: &atomic.AtomicInt) {
    permit := permits.AcquirePermit(io, 2) else {
        _ = canceled.Add(1)
        return
    }
    permit.Release()
}

WaitQueue(io: Io, queue: &Chan[int], canceled: &atomic.AtomicInt) {
    _ = queue.Recv(io) else {
        _ = canceled.Add(1)
        return
    }
}

CheckCancellation(a: &Arena, world: mut sim.Sim): StoreError!void {
    io := world.Io()
    try Bootstrap(a, io)
    var state := Ledger.New()
    try Commit(io, mut state, TransferAt(0))
    holder := try fs.OpenWith(io, Journal, fs.ReadWrite)
    defer holder.Abandon()
    try holder.Lock(io, fs.LockMode.Exclusive)
    waiter := try fs.OpenWith(io, Journal, fs.ReadWrite)
    defer waiter.Abandon()
    if try waiter.TryLock(io, fs.LockMode.Shared) {
        fail Mismatch
    }
    // A canceled lock wait, a blocked receiver and a weighted request
    // all share the same scope deadline. No host clock is consulted.
    queue := try Chan[int].New(a.Alloc(), 1)
    defer queue.Free(a.Alloc())
    permits := sync.Semaphore.New(1)
    canceled := atomic.AtomicInt.New(0)
    start := time.Now(io)
    var expired := false
    var refused := false
    scope sc := io.Scope() {
        sc.CancelAfter(time.Millis(5))
        sc.go WaitAdmission(io, &permits, &canceled)
        sc.go WaitQueue(io, &queue, &canceled)
        waiter.Lock(io, fs.LockMode.Shared) else e {
            match e {
                Canceled { _ = canceled.Add(1) }
                _ { fail e }
            }
        }
        expired = sc.Expired()
        Checkpoint(a, io, state) else e {
            match e {
                Canceled { refused = true }
                _ { fail e }
            }
        }
    }
    if !expired || !refused || canceled.Load() != 3 || time.Now(io).Since(start).Nanos() < 5_000_000 {
        fail Mismatch
    }
    try CheckCapacity(&permits, 1)
    // The denied receiver must not consume a value sent after the cut.
    queue.Send(io, 37) else fail Mismatch
    value := queue.Recv(io) else fail Mismatch
    if value != 37 {
        fail Mismatch
    }
    try holder.Unlock(io)
    if !(try waiter.TryLock(io, fs.LockMode.Exclusive)) {
        fail Mismatch
    }
    try waiter.Unlock(io)
    if (try ReadSnapshot(io)).seq != 0 {
        fail Mismatch
    }
    try CheckNames(a, io)
    try CheckDisk(io, state)
}
