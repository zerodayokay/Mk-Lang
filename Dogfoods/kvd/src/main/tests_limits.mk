// Why: a fixed transcript must survive a busy machine. A live operator
// still needs to know about a slow command.
// What: the default, verbose and live decisions at a threshold.
// How: pass durations directly without measuring a clock.

import src.server

test "Kvd transcript omits elapsed warnings without muting the server" {
    live := server.Config.Default()
    Assert(live.slow_micros == 250000)
    Assert(!live.LogSlow(250000))
    Assert(live.LogSlow(250001))
    Assert(DemoSettings(true).LogSlow(250001))
    Assert(!DemoSettings(false).LogSlow(250001))
    Assert(!DemoSettings(false).LogSlow(9_223_372_036_854_775))
}

test "Kvd duration boundaries reject the next millisecond before scaling" (sys: &System) {
    a := sys.arena
    flags := [
        "--idle-ms",
        "9223372036854",
        "--request-ms",
        "9223372036854",
        "--slow-ms",
        "9223372036854775",
    ]
    args := try ParseArgs(a, &flags, &ServeFlags)
    max := try ConfigFrom(&args)
    Assert(max.slow_micros == 9223372036854775000)
    Assert(max.idle_millis == 9223372036854 && max.request_millis == 9223372036854)
    for flag in ["--idle-ms", "--request-ms", "--slow-ms"] {
        value := if flag == "--slow-ms" { "9223372036854776" } else { "9223372036855" }
        pair := [flag, value]
        bad := try ParseArgs(a, &pair, &ServeFlags)
        match ConfigFrom(&bad) {
            ok(_) { Assert(false) }
            err(_) {}
        }
    }
    for value in ["0", "9223372036854", "9223372036855"] {
        pair := ["--timeout-ms", value]
        admin := try ParseArgs(a, &pair, &AdminFlags)
        match admin.Millis("--timeout-ms", 1, 5000) {
            ok(n) { Assert(n == 9223372036854) }
            err(_) { Assert(value != "9223372036854") }
        }
    }
}
