// Why: a returned error, a canceled call and a lost acknowledgement
// require different recovery behavior.
// What: FaultMatrix, RestartSweep, CheckNames and CheckOpenModes.
// How: perform actual filesystem calls on simulated worlds and compare
// the post-restart state with the model, including a full audit.

import std.fs
import std.sim

TransferAt(i: int): Transfer {
    return Transfer(src: i % Accounts, dst: (i + 1) % Accounts, amount: Cast[u32](1 + i % 7))
}

CheckStale(old: Io): StoreError!void {
    file := fs.Open(old, Journal) else e {
        match e {
            Canceled { return }
            _ { fail e }
        }
    }
    file.Abandon()
    fail Mismatch
}

// A failed replacement must leave a readable old checkpoint and no
// leftover temporary name in a live, non-crashed world.
CheckNames(a: &Arena, io: Io): StoreError!void {
    var dir := try fs.Dir.Open(io, Directory)
    defer dir.Close()
    var saw_log := false
    var saw_point := false
    for {
        entry := (try dir.Next(a, io)) else {
            break
        }
        name := entry.name.Str() else {
            fail Mismatch
        }
        if name == "journal" && !saw_log {
            saw_log = true
        } else if name == "checkpoint" && !saw_point {
            saw_point = true
        } else {
            fail Mismatch
        }
    }
    if !saw_log || !saw_point {
        fail Mismatch
    }
}

CheckOpenModes(io: Io): StoreError!void {
    // The append handle grants no read access, even through a positioned
    // read. A failed read must leave the caller's buffer intact.
    file := try fs.OpenWith(io, Journal, fs.Append)
    defer file.Abandon()
    var out: [1]u8 = [0xAA]
    var denied := false
    _ = file.ReadAt(io, 0, mut out) else e {
        match e {
            fs.Denied { denied = true }
            _ { fail e }
        }
    }
    if !denied || out[0] != 0xAA {
        fail Mismatch
    }
    // A positioned write through Append could silently append on some
    // systems. The public API must reject it before writing.
    _ = file.WriteAt(io, 0, "x".AsBytes()) else e {
        match e {
            fs.Unsupported { return }
            _ { fail e }
        }
    }
    fail Mismatch
}

FaultCommit(a: &Arena, world: mut sim.Sim, op: sim.Op): StoreError!void {
    io := world.Io()
    var state := (try Audit(io))
    prior := state
    transfer := TransferAt(state.seq)
    world.FailNext(op, sim.Fault.NoSpace)
    var failed := false
    Commit(io, mut state, transfer) else e {
        match e {
            fs.NoSpace { failed = true }
            _ { fail e }
        }
    }
    if !failed || !prior.Same(&state) {
        fail Mismatch
    }
    // A sync failure can leave visible, uncommitted bytes. Only restart
    // resolves this campaign's uncertain outcome.
    fresh := world.Restart()
    try CheckStale(io)
    try CheckDisk(fresh, prior)
    try Commit(fresh, mut state, transfer)
    try Checkpoint(a, fresh, state)
    try CheckDisk(world.Restart(), state)
}

FaultCheckpoint(a: &Arena, world: mut sim.Sim, op: sim.Op): StoreError!void {
    io := world.Io()
    old := try ReadSnapshot(io)
    var state := try Audit(io)
    try Commit(io, mut state, TransferAt(state.seq))
    world.FailNext(op, sim.Fault.Denied)
    var failed := false
    Checkpoint(a, io, state) else e {
        match e {
            fs.Denied { failed = true }
            _ { fail e }
        }
    }
    if !failed {
        fail Mismatch
    }
    try CheckNames(a, io)
    if !old.Same(&(try ReadSnapshot(io))) {
        fail Mismatch
    }
    // The committed log may be ahead of the snapshot.
    fresh := world.Restart()
    try CheckDisk(fresh, state)
    try Checkpoint(a, fresh, state)
}

FaultMatrix(a: &Arena, world: mut sim.Sim): StoreError!Ledger {
    try Bootstrap(a, world.Io())
    for op in [sim.Op.Open, sim.Op.Write, sim.Op.Sync] {
        try FaultCommit(a, world, op)
        try FaultCheckpoint(a, world, op)
    }
    io := world.Io()
    try CheckOpenModes(io)
    // A transient read error is not evidence of corruption. Preserve
    // everything and retry exactly the same operation in the same run.
    world.FailNext(sim.Op.Read, sim.Fault.Denied)
    var read_failed := false
    _ = Recover(io) else e {
        match e {
            fs.Denied { read_failed = true }
            _ { fail e }
        }
    }
    if !read_failed {
        fail Mismatch
    }
    state := try Audit(io)
    try CheckDisk(io, state)
    return state
}

struct Result {
    commits: int
    replayed: int
    digest: u32
}

// The crash point may fall inside the append, after acknowledgement
// or outside the run. Compare only acknowledged state, and run both
// recovery paths before committing the next transaction.
CrashTrial(a: &Arena, seed: u64): StoreError!Result {
    var world := try sim.Sim.New(a, seed)
    defer world.Free()
    io := world.Io()
    try Bootstrap(a, io)
    var state := Ledger.New()
    try Commit(io, mut state, TransferAt(0))
    try Checkpoint(a, io, state)
    world.CrashAfterRandomOps()
    for i in 1..17 {
        Commit(io, mut state, TransferAt(i)) else e {
            match e {
                Canceled { break }
                _ { fail e }
            }
        }
    }
    fresh := world.Restart()
    try CheckStale(io)
    recovered := try Recover(fresh)
    if !state.Same(&recovered.ledger) || recovered.repaired != 0 {
        fail Mismatch
    }
    try CheckDisk(fresh, state)
    return Result(commits: state.seq - 1, replayed: recovered.replayed, digest: state.digest)
}

RestartSweep(sys: &System, count: int): StoreError!int {
    var scratch := try sys.arena.Sub()
    defer scratch.Free()
    var interrupted := 0
    for i in 0..count {
        seed := Cast[u64](i + 1)
        first := try CrashTrial(&scratch, seed)
        scratch.Reset()
        second := try CrashTrial(&scratch, seed)
        if first.commits != second.commits || first.commits != first.replayed ||
            second.commits != second.replayed || first.digest != second.digest {
            fail Mismatch
        }
        if first.commits < 16 {
            interrupted += 1
        }
        scratch.Reset()
    }
    // The standard sweep must include both a crash and a complete run.
    if count >= 64 && (interrupted == 0 || interrupted == count) {
        fail Mismatch
    }
    return interrupted
}
