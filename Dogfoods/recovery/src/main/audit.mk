// Why: a repair tool must leave a corrupt full record untouched while
// still recovering a committed prefix followed by a short write.
// What: TailSweep, DamageSweep, SemanticDamage and StorageLimits.
// How: create small deterministic disk images with public fs calls.
// Check every tail length and every byte of both wire formats. For
// semantic corruption also recompute the checksum before starting recovery.

import std.fs
import std.sim

Install(a: &Arena, io: Io, path: str, bytes: []u8): StoreError!void {
    try fs.WriteAtomic(a, io, path, bytes)
}

RequireBytes(io: Io, path: str, expected: []u8): StoreError!void {
    file := try fs.Open(io, path)
    defer file.Abandon()
    if try file.Size(io) != i64(expected.Len()) {
        fail Mismatch
    }
    var scratch: [128]u8 = [0; 128]
    var at := 0
    for at < expected.Len() {
        remain := expected.Len() - at
        take := if remain < scratch.Len() { remain } else { scratch.Len() }
        try ReadExact(&file, io, i64(at), mut scratch[..take])
        for i in 0..take {
            if scratch[i] != expected[at + i] {
                fail Mismatch
            }
        }
        at += take
    }
}

WriteTail(io: Io, tail: []u8): StoreError!void {
    var f := try fs.OpenWith(io, Journal, fs.Append)
    defer f.Abandon()
    try f.WriteAll(io, tail)
    try f.Sync(io)
}

TailSweep(a: &Arena, world: mut sim.Sim): StoreError!void {
    try Bootstrap(a, world.Io())
    var state := Ledger.New()
    try Commit(world.Io(), mut state, TransferAt(0))
    var frame: [FrameBytes]u8 = [0; FrameBytes]
    _ = try Prepare(state, TransferAt(1), mut frame)
    for length in 1..FrameBytes {
        try WriteTail(world.Io(), frame[..length])
        io := world.Restart()
        var rejected := false
        _ = Audit(io) else e {
            match e {
                PartialFrame { rejected = true }
                _ { fail e }
            }
        }
        if !rejected {
            fail Mismatch
        }
        run := try Recover(io)
        if run.repaired != length || run.replayed != 1 || !run.ledger.Same(&state) {
            fail Mismatch
        }
        // Repair itself must be durable. Reopening after a second crash
        // cannot find the torn bytes again.
        second := try Recover(world.Restart())
        if second.repaired != 0 || !second.ledger.Same(&state) {
            fail Mismatch
        }
    }
    try Commit(world.Io(), mut state, TransferAt(1))
    try CheckDisk(world.Restart(), state)
}

MustRejectFrame(io: Io): StoreError!void {
    _ = Recover(io) else e {
        match e {
            BadFrame { return }
            _ { fail e }
        }
    }
    fail Mismatch
}

MustRejectSnapshot(io: Io): StoreError!void {
    _ = Recover(io) else e {
        match e {
            BadSnapshot { return }
            _ { fail e }
        }
    }
    fail Mismatch
}

DamageSweep(a: &Arena, world: mut sim.Sim): StoreError!void {
    try Bootstrap(a, world.Io())
    var frame: [FrameBytes]u8 = [0; FrameBytes]
    after := try Prepare(Ledger.New(), TransferAt(0), mut frame)
    for i in 0..frame.Len() {
        var bad := frame
        bad[i] = bad[i] ^ 1
        try Install(a, world.Io(), Journal, &bad)
        io := world.Restart()
        try MustRejectFrame(io)
        try RequireBytes(io, Journal, &bad)
    }
    try Install(a, world.Io(), Journal, &frame)
    snapshot := after.Encode()
    for i in 0..snapshot.Len() {
        var bad := snapshot
        bad[i] = bad[i] ^ 1
        try Install(a, world.Io(), Snapshot, &bad)
        io := world.Restart()
        try MustRejectSnapshot(io)
        try RequireBytes(io, Snapshot, &bad)
    }
    try Install(a, world.Io(), Snapshot, &snapshot)
    try CheckDisk(world.Restart(), after)
}

// A matching CRC cannot excuse a sequence gap, an overdraft or a
// mismatched checkpoint. None is a torn tail.
SemanticDamage(a: &Arena, io: Io): StoreError!void {
    var frame: [FrameBytes]u8 = [0; FrameBytes]
    after := try Prepare(Ledger.New(), TransferAt(0), mut frame)
    try Checkpoint(a, io, Ledger.New())
    for offset in [4, 16] {
        var changed := frame
        changed[offset] = changed[offset] ^ 1
        _ = Seal(mut changed)
        try Install(a, io, Journal, &changed)
        var rejected := false
        _ = Recover(io) else e {
            match e {
                OutOfOrder { rejected = true }
                _ { fail e }
            }
        }
        if !rejected {
            fail Mismatch
        }
        try RequireBytes(io, Journal, &changed)
    }
    for amount in [u32(0), Opening + 1, u32(0xFFFF_FFFF)] {
        var changed := frame
        PutWord(mut changed, 12, amount)
        _ = Seal(mut changed)
        try Install(a, io, Journal, &changed)
        var rejected := false
        _ = Recover(io) else e {
            match e {
                Rejected { rejected = true }
                _ { fail e }
            }
        }
        if !rejected {
            fail Mismatch
        }
    }
    var unknown_flag := frame
    unknown_flag[10] = 1
    _ = Seal(mut unknown_flag)
    try Install(a, io, Journal, &unknown_flag)
    try WriteTail(io, "short".AsBytes())
    try MustRejectFrame(io)
    file := try fs.Open(io, Journal)
    defer file.Abandon()
    if try file.Size(io) != i64(FrameBytes + 5) {
        fail Mismatch
    }
    try Install(a, io, Journal, &frame)
    // A snapshot with a conserved, but wrong, split of the same supply
    // passes the cheap checks. The full independent replay must catch it.
    var fork := after
    fork.balances[0] += 1
    fork.balances[1] -= 1
    try Checkpoint(a, io, fork)
    var bad_point := false
    _ = Audit(io) else e {
        match e {
            BadSnapshot { bad_point = true }
            _ { fail e }
        }
    }
    if !bad_point {
        fail Mismatch
    }
    var inflated := after.Encode()
    PutWord(mut inflated, HeaderBytes, 0xFFFF_FFFF)
    _ = Seal(mut inflated)
    try Install(a, io, Snapshot, &inflated)
    try MustRejectSnapshot(io)
    try Checkpoint(a, io, after)
    try CheckDisk(io, after)
}

// Use sparse growth to present oversized input without allocating it.
// Recovery must apply its resource bound before reading any journal frame.
StorageLimits(io: Io): StoreError!void {
    var file := try fs.OpenWith(io, Journal, fs.ReadWrite)
    defer file.Abandon()
    original := try file.Size(io)
    for size in [JournalLimit + 1, i64(1) << 40] {
        try file.Truncate(io, size)
        var rejected := false
        _ = Recover(io) else e {
            match e {
                WrongSize { rejected = true }
                _ { fail e }
            }
        }
        if !rejected || try file.Size(io) != size {
            fail Mismatch
        }
        try file.Truncate(io, size - 1)
        var hole: [4]u8 = [0xFF; 4]
        try ReadExact(&file, io, size - 5, mut hole)
        if Word(&hole, 0) != 0 {
            fail Mismatch
        }
        try file.Truncate(io, original)
    }
    try file.Sync(io)
    _ = try Audit(io)
}
