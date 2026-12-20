// Why: a user needs a reproducible way to exercise transaction and
// recovery rules without setting up a database or writing to a host disk.
// What: recovery apply, workers, faults, sweep, tails, damage and cancel.
// How: validate numeric input before narrowing or allocating. Every run
// owns a private simulated filesystem. Exit 2 means invalid arguments,
// 3 a rejected transaction, and 1 a failed invariant or storage operation.

import std.sim

error Usage

type RunError = Usage | StoreError | WriteError

Number(s: str, lo: int, hi: int): Usage!int {
    if s.Len() == 0 || s.Len() > 10 {
        fail Usage
    }
    for c in s.AsBytes() {
        if c < b'0' || c > b'9' {
            fail Usage
        }
    }
    n := s.ParseInt() else {
        fail Usage
    }
    if n < i64(lo) || n > i64(hi) {
        fail Usage
    }
    return int(n)
}

ParseTransfer(s: str): Usage!Transfer {
    (before: src, after: rest) := s.SplitOnce(":") else {
        fail Usage
    }
    (before: dst, after: amount) := rest.SplitOnce(":") else {
        fail Usage
    }
    return Transfer(
        src: try Number(src, 0, Accounts - 1),
        dst: try Number(dst, 0, Accounts - 1),
        amount: Cast[u32](try Number(amount, 1, int(Supply))),
    )
}

Summary(sys: &System, ledger: Ledger): WriteError!void {
    try sys.Print("commits {seq} digest {digest:08x}\n", (seq: ledger.seq, digest: ledger.digest))
    for i in 0..Accounts {
        try sys.Print("account {i} = {amount}\n", (i, amount: ledger.balances[i]))
    }
}

ApplyBatch(sys: &System, world: mut sim.Sim, args: []str): RunError!void {
    if args.Len() == 0 || args.Len() > MaxFrames {
        fail Usage
    }
    for arg in args {
        _ = try ParseTransfer(arg)
    }
    io := world.Io()
    try Bootstrap(sys.arena, io)
    var state := Ledger.New()
    for arg in args {
        t := try ParseTransfer(arg)
        try Commit(io, mut state, t)
        if state.seq % 64 == 0 {
            try Checkpoint(sys.arena, io, state)
        }
    }
    fresh := world.Restart()
    try CheckStale(io)
    try CheckDisk(fresh, state)
    try Summary(sys, state)
}

Run(sys: &System, args: []str): RunError!void {
    if args.Len() == 0 {
        fail Usage
    }
    if args[0] == "sweep" && args.Len() == 2 {
        n := try Number(args[1], 1, 512)
        interrupted := try RestartSweep(sys, n)
        try sys.Print("seeds {n} interrupted {interrupted} replay identical\n", (n, interrupted))
        return
    }
    if args[0] == "workers" && args.Len() == 3 {
        seed := Cast[u64](try Number(args[1], 1, 1_000_000))
        rounds := try Number(args[2], 1, MaxRounds)
        var world := try sim.Sim.New(sys.arena, seed)
        defer world.Free()
        state := try RunWorkers(sys.arena, mut world, rounds)
        // The cross-producer order may change with the seed. Report
        // checked totals, never the digest of that order.
        try sys.Print("workers {Accounts} committed {seq} credits {Supply}\n", (seq: state.seq, Accounts, Supply))
        return
    }
    var world := try sim.Sim.New(sys.arena, 7)
    defer world.Free()
    if args[0] == "follow" {
        try Follow(sys, world.Io(), args[1..])
        return
    }
    if args[0] == "apply" {
        try ApplyBatch(sys, mut world, args[1..])
        return
    }
    if args.Len() != 1 {
        fail Usage
    }
    match args[0] {
        "faults" {
            state := try FaultMatrix(sys.arena, mut world)
            try sys.Print("journal and checkpoint faults recovered\n")
            try Summary(sys, state)
        }
        "cancel" {
            try CheckCancellation(sys.arena, mut world)
            try sys.Print("deadline canceled lock, queue and permit waits\n")
        }
        "tails" {
            try TailSweep(sys.arena, mut world)
            try sys.Print("repaired all {n} torn tails durably\n", (n: FrameBytes - 1))
        }
        "damage" {
            try DamageSweep(sys.arena, mut world)
            try SemanticDamage(sys.arena, world.Io())
            try StorageLimits(world.Io())
            try sys.Print("refused {n} byte changes, invalid histories and oversized logs\n", (n: FrameBytes + SnapshotBytes))
        }
        _ { fail Usage }
    }
}

export Main(sys: &System): WriteError!int {
    Run(sys, sys.args[1..]) else e {
        match e {
            Usage {
                try sys.PrintErr("usage: recovery apply|follow SRC:DST:AMOUNT... | workers SEED ROUNDS | sweep COUNT | faults | cancel | tails | damage\n")
                return 2
            }
            Rejected {
                try sys.PrintErr("recovery: transfer rejected\n")
                return 3
            }
            _ {
                try sys.PrintErr("recovery: {e}\n", (e))
                return 1
            }
        }
    }
    return 0
}
