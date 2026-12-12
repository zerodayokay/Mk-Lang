// Why: publication must follow durable storage. Recovery must distinguish
// a torn final append from damaged data in a complete frame.
// What: Bootstrap, Commit, Checkpoint, Recover, Audit and their fixed-size
// disk reads.
// How: one writer locks the journal for each append. Fast recovery checks
// the checkpoint against the last frame it covers. Audit replays from
// genesis without changing the disk. Neither allocates by the file size.

import std.fs

const Directory = "/ledger"
const Journal = "/ledger/journal"
const Snapshot = "/ledger/checkpoint"
const JournalLimit: i64 = i64(FrameBytes) * i64(MaxFrames)

error PartialFrame
error WrongSize
error Busy

type StoreError = LedgerError | fs.Error | OutOfMemory | PartialFrame | WrongSize | Busy

Bootstrap(a: &Arena, io: Io): StoreError!void {
    try fs.MakeDir(io, Directory)
    try fs.WriteAtomic(a, io, Journal, "".AsBytes())
    try Checkpoint(a, io, Ledger.New())
}

Checkpoint(a: &Arena, io: Io, current: Ledger): StoreError!void {
    if !current.Check() {
        fail Mismatch
    }
    data := current.Encode()
    try fs.WriteAtomic(a, io, Snapshot, &data)
    try fs.SyncDir(io, Directory)
}

ReadExact(file: &fs.File, io: Io, at: i64, out: mut []u8): StoreError!void {
    var got := 0
    for got < out.Len() {
        n := try file.ReadAt(io, at + i64(got), mut out[got..])
        if n == 0 {
            fail PartialFrame
        }
        got += n
    }
}

ReadSnapshot(io: Io): StoreError!Ledger {
    file := try fs.Open(io, Snapshot)
    defer file.Abandon()
    if try file.Size(io) != i64(SnapshotBytes) {
        fail WrongSize
    }
    var buf: [SnapshotBytes]u8 = [0; SnapshotBytes]
    try ReadExact(&file, io, 0, mut buf)
    return try Decode(&buf)
}

ReadFrame(file: &fs.File, io: Io, seq: int): StoreError![FrameBytes]u8 {
    var frame: [FrameBytes]u8 = [0; FrameBytes]
    try ReadExact(file, io, i64((seq - 1) * FrameBytes), mut frame)
    return frame
}

// A second writer with a stale in-memory sequence may obtain the lock.
// Reject its append under that lock before it can fork the journal.
Commit(io: Io, current: mut Ledger, t: Transfer): StoreError!void {
    var frame: [FrameBytes]u8 = [0; FrameBytes]
    next := try Prepare(*current, t, mut frame)
    var file := try fs.OpenWith(io, Journal, fs.ReadWrite)
    defer file.Abandon()
    if !(try file.TryLock(io, fs.LockMode.Exclusive)) {
        fail Busy
    }
    at := try file.Seek(io, 0, fs.Whence.End)
    if at != i64(current.seq * FrameBytes) {
        fail OutOfOrder
    }
    try file.WriteAll(io, &frame)
    try file.SyncData(io)
    *current = next
}

struct Recovery {
    ledger: Ledger
    replayed: int
    repaired: int
}

// Simulate a cold start. The writer and the recovery lock must agree
// about the disk generation. A checkpoint ahead of the log is invalid.
Recover(io: Io): StoreError!Recovery {
    var file := try fs.OpenWith(io, Journal, fs.ReadWrite)
    defer file.Abandon()
    if !(try file.TryLock(io, fs.LockMode.Exclusive)) {
        fail Busy
    }
    var current := try ReadSnapshot(io)
    size := try file.Size(io)
    if size < 0 || size > JournalLimit {
        fail WrongSize
    }
    count := int(size) / FrameBytes
    start := current.seq
    if start > count {
        fail OutOfOrder
    }
    if start != 0 {
        base := try ReadFrame(&file, io, start)
        if !FrameValid(&base) || Word(&base, 4) != Cast[u32](start) || Word(&base, 20) != current.digest {
            fail BadSnapshot
        }
    }
    for i in start..count {
        frame := try ReadFrame(&file, io, i + 1)
        try Replay(mut current, &frame)
    }
    // Only after validating the complete prefix can a torn tail be removed.
    tail := int(size) % FrameBytes
    if tail > 0 {
        try file.Truncate(io, i64(count * FrameBytes))
        try file.Sync(io)
    }
    return Recovery(ledger: current, replayed: count - start, repaired: tail)
}

// A full audit does not trust checkpoint balances. Read in batches so
// the number of successful reads grows with blocks rather than records.
Audit(io: Io): StoreError!Ledger {
    file := try fs.Open(io, Journal)
    defer file.Abandon()
    if !(try file.TryLock(io, fs.LockMode.Shared)) {
        fail Busy
    }
    size := try file.Size(io)
    if size < 0 || size > JournalLimit {
        fail WrongSize
    }
    if int(size) % FrameBytes != 0 {
        fail PartialFrame
    }
    point := try ReadSnapshot(io)
    count := int(size) / FrameBytes
    if point.seq > count {
        fail OutOfOrder
    }
    var current := Ledger.New()
    var buf: [64 * FrameBytes]u8 = [0; 64 * FrameBytes]
    for current.seq < count {
        remaining := count - current.seq
        batch := if remaining < 64 { remaining } else { 64 }
        try ReadExact(&file, io, i64(current.seq * FrameBytes), mut buf[..batch * FrameBytes])
        for index in 0..batch {
            off := index * FrameBytes
            try Replay(mut current, buf[off..off + FrameBytes])
            if current.seq == point.seq && !current.Same(&point) {
                fail BadSnapshot
            }
        }
    }
    if !current.Check() {
        fail Mismatch
    }
    return current
}

CheckDisk(io: Io, expected: Ledger): StoreError!void {
    fast := try Recover(io)
    full := try Audit(io)
    if !expected.Same(&fast.ledger) || !expected.Same(&full) {
        fail Mismatch
    }
}
