// Why: connection refusal must not depend on which local ports are open.
// What: the health command reports a failed connection and exits with 1.
// How: use the same session and script with an empty simulated network.

import std.sim

test "Notes reports a refused health connection" (sys: &System) {
    var network := try sim.Sim.New(sys.arena, 9)
    defer network.Free()
    al := sys.heap.Alloc()
    var session := Session(
        base: "http://127.0.0.1:18559",
        out: HeapText.New(al),
        err: HeapText.New(al),
        code: 0,
        attempts: 1,
    )
    defer session.Free(al)
    command := ["health"]
    script := [command[..]]
    Script(sys.heap, network.Io(), mut session, script[..])
    Assert(session.code == 1 && session.out.Str() == "")
    Assert(session.err.Str() == "notes: health: Refused\n")
}
