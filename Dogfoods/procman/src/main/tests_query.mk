// Why: the host can silently drop a connection to an unused port.
// What: exact stderr, stdout and status of a refused health query.
// How: the standard library simulator has no status listener.

import std.sim

test "Procman refuses a status query on an empty network" (sys: &System) {
    var simnet := try sim.Sim.New(sys.arena, 7)
    defer simnet.Free()
    var stdout := Text.New(sys.arena)
    var stderr := Text.New(sys.arena)
    {
        var out := stdout.Writer()
        var err := stderr.Writer()
        paths := ["health"]
        code := try QueryStatus(sys.arena, simnet.Io(), "127.0.0.1:1", &paths, mut out, mut err)
        Assert(code == 4)
    }
    Assert(stdout.Len() == 0)
    Assert(stderr.Str() == "procman: status port 127.0.0.1:1: Refused\n")
}
