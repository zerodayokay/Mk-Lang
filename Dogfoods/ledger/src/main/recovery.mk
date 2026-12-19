// Why: a dry run should demonstrate what survives loss of power during
// a real import, then prove that the completed file is idempotent.
// What: Rehearse and its isolated database sessions.
// How: use the same importer against a std.sim disk. Restart while a
// transaction is open, then restart after commit and replay the file.

import std.fs
import std.sim
import sqlite

const DrillFile = "rehearsal.db"
const DrillLimit = 4096

Interrupt(
    a: &Arena, s: mut sim.Sim, source: Io, file: str, cfg: &Settings, after: int,
): Error!Io {
    io := s.Io()
    db := try sqlite.Open(a, io, DrillFile)
    defer db.Close()
    try ConfigureWriter(a, io, &db)
    var f := try fs.Open(source, file)
    onerr f.Abandon()
    try db.BeginImmediate(io)
    onerr db.RollbackOpen()
    _ = try StageFile(a, io, &db, source, mut f, cfg, after)
    try f.Close(source)
    // Reboot before any deferred Close can roll the transaction back.
    return s.Restart()
}

Replay(
    a: &Arena, io: Io, source: Io, file: str, cfg: &Settings,
    expect: int,
): Error!Receipt {
    db := try sqlite.Open(a, io, DrillFile)
    defer db.Close()
    try db.EnableWal(io, sqlite.SyncMode.Full)
    prior := try Audit(a, io, &db)
    if prior.count != expect { fail DrillFailed(reason: "unexpected count after restart") }
    var f := try fs.Open(source, file)
    onerr f.Abandon()
    try db.BeginImmediate(io)
    onerr db.RollbackOpen()
    receipt := try StageFile(a, io, &db, source, mut f, cfg, 0)
    try f.Close(source)
    try db.Commit(io)
    totals := try Audit(a, io, &db)
    if totals.count != expect + receipt.added { fail DrillFailed(reason: "unexpected count after replay") }
    return receipt
}

Rehearse(
    sys: &System,
    a: &Arena,
    cfg: &Settings,
    file: str,
    after: int,
    out: mut Writer,
): Error!void {
    var settings := *cfg
    if settings.max_rows > DrillLimit { settings.max_rows = DrillLimit }
    if after > settings.max_rows { fail DrillFailed(reason: "cut exceeds rehearsal limit") }
    var world := try sim.Sim.New(a, 481)
    defer world.Free()
    io := try Interrupt(a, mut world, sys.io, file, &settings, after)
    first := try Replay(a, io, sys.io, file, &settings, 0)
    again := try Replay(a, world.Restart(), sys.io, file, &settings, first.added)
    if again.added != 0 || again.repeated != first.read {
        fail DrillFailed(reason: "input changed during rehearsal")
    }
    try Print(out, "interrupted after {after}, recovered 0 transfers\n", (after))
    try first.Write(out)
    try Print(out, "restart verified {n} transfers, replay added 0\n", (n: first.added))
}
