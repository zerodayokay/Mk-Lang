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
