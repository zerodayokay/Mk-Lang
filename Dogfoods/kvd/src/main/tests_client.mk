// Why: an unused loopback port need not refuse a connection promptly.
// What: a refused client command, including arguments and exit status.
// How: use an empty simulated network. Compare the entire diagnostic.

import std.sim

test "Kvd refused connection reports the address and fails the command" (sys: &System) {
    var simnet := try sim.Sim.New(sys.arena, 12)
    defer simnet.Free()
    for address in ["127.0.0.1:1", "localhost:1"] {
        var t := Text.New(sys.arena)
        {
            var err := t.Writer()
            args := ["--addr", address, "PING"]
            Assert(ClientCommand(sys, simnet.Io(), &args, mut err) == 1)
        }
        if address == "localhost:1" {
            Assert(t.Str() == "kvd: connect to localhost:1: Refused\n")
        } else {
            Assert(t.Str() == "kvd: connect to 127.0.0.1:1: Refused\n")
        }
    }
}
