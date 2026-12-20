// Why: command output cannot verify that stale handles remain attached
// to their original contents or stale clients cannot fork the journal.
// What: publication, writer exclusion, queues and deadlines.
// How: each test uses a new in-memory simulator with an explicit seed.

import std.fs
import std.sim

test "recovery checkpoint publication preserves open readers" (sys: &System) {
    var world := sim.Sim.New(sys.arena, 3).Must()
    defer world.Free()
    io := world.Io()
    Bootstrap(sys.arena, io).Must()
    reader := fs.Open(io, Snapshot).Must()
    defer reader.Abandon()
    var state := Ledger.New()
    Commit(io, mut state, TransferAt(0)).Must()
    Checkpoint(sys.arena, io, state).Must()
    var buf: [SnapshotBytes]u8 = [0; SnapshotBytes]
    ReadExact(&reader, io, 0, mut buf).Must()
    old := Decode(&buf).Must()
    now := ReadSnapshot(io).Must()
    initial := Ledger.New()
    Assert(old.Same(&initial) && now.Same(&state))
    CheckDisk(io, state).Must()
}

test "recovery stale writer fails before modifying state or journal" (sys: &System) {
    var world := sim.Sim.New(sys.arena, 4).Must()
    defer world.Free()
    io := world.Io()
    Bootstrap(sys.arena, io).Must()
    var state := Ledger.New()
    var stale := state
    Commit(io, mut state, TransferAt(0)).Must()
    var rejected := false
    Commit(io, mut stale, TransferAt(1)) else e {
        match e {
            OutOfOrder { rejected = true }
            _ {}
        }
    }
    initial := Ledger.New()
    Assert(rejected && stale.Same(&initial))
    CheckDisk(io, state).Must()
}

test "recovery workers conserve supply across restart" (sys: &System) {
    var world := sim.Sim.New(sys.arena, 5).Must()
    defer world.Free()
    state := RunWorkers(sys.arena, mut world, 2).Must()
    Assert(state.seq == 16 && state.Check())
}

test "recovery deadline leaves resources reusable" (sys: &System) {
    var world := sim.Sim.New(sys.arena, 6).Must()
    defer world.Free()
    CheckCancellation(sys.arena, mut world).Must()
}

test "recovery follower catches up after coalesced and redundant notifications" (sys: &System) {
    var world := try sim.Sim.New(sys.arena, 37)
    defer world.Free()
    io := world.Io()
    try Bootstrap(sys.arena, io)
    var writer := Ledger.New()
    var copy := Ledger.New()
    try Commit(io, mut writer, Transfer(src: 0, dst: 1, amount: 55))
    try Commit(io, mut writer, Transfer(src: 1, dst: 3, amount: 31))
    try CatchUp(io, mut copy)
    Assert(copy.seq == 2 && copy.Same(&writer))
    try CatchUp(io, mut copy)
    Assert(copy.Same(&writer))
}
