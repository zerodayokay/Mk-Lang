// Why: reading a configuration must respect limits and report Io failures
// even when the file has valid TOML in the prefix already received.
//
// What: Config file tests for exact limits, error positions and recovery.
//
// How: run against a simulated file and exercise the accessors and errors a
// hand-written client sees. Reopen after failed reads and compare results.

import std.sim
import std.fs
import toml

test "Config file obeys the byte cap before parsing and closes on errors" (sys: &System) {
    a := sys.arena
    var s := try sim.Sim.New(a, 1)
    defer s.Free()
    path := "settings.toml"
    var text := Text.New(a)
    try text.Push("#")
    for _ in 0..4100 { try text.Push("x") }
    try text.Push("\r\nport=443")
    data := text.Done()
    try fs.WriteAll(s.Io(), path, data.AsBytes())
    var lim := toml.Limits.Default()
    lim.bytes = data.Len() - 1
    match Read(a, s.Io(), path, lim) {
        ok(_) { Assert(false) }
        err(e) {
            match e {
                toml.Invalid(problem, line, column, offset) {
                    Assert(problem == toml.Problem.TooLarge && line == 2 && column == 8)
                    Assert(offset == lim.bytes)
                }
                _ { Assert(false) }
            }
        }
    }
    lim.bytes = data.Len()
    for op in [sim.Op.Open, sim.Op.Read] {
        s.FailNext(op, sim.Fault.Denied)
        _ = Read(a, s.Io(), path, lim) else e {
            Assert(match e {
                fs.Denied { true }
                _ { false }
            })
            continue
        }
        Assert(false)
    }
    doc := try Read(a, s.Io(), path, lim)
    Assert(doc.Get("port").Must().Integer().Must() == 443)
    bad: [2]u8 = [0xC0, 0xFF]
    try fs.WriteAll(s.Io(), path, &bad)
    _ = Read(a, s.Io(), path, lim) else e {
        Assert(match e {
            Utf8Error { true }
            _ { false }
        })
        try fs.WriteAll(s.Io(), path, "port=0".AsBytes())
        Assert((try Read(a, s.Io(), path, lim)).Get("port").Must().Integer().Must() == 0)
        return
    }
    Assert(false)
}

test "Config manual layers check a selected table and distinguish source types" (sys: &System) {
    a := sys.arena
    doc := try toml.Parse(a, "[group]\na=4\nb=1.5\nc=true\nd='d'\n", toml.Limits.Default())
    env := [Bind.Text("a", some("0")), Bind.Text("b", some("-0.625")), Bind.Text("d", none)]
    args := [Bind.Bool("c", some(false))]
    layers := Layers(
        file: doc.Get("group"),
        environment: &env,
        arguments: &args,
        unknown: Unknown.Reject,
    )
    try layers.Check(&["a", "b", "c", "d"])
    Assert((try layers.Pick("a", 0).Int(none)).Must() == 0)
    Assert((try layers.Pick("b", 1).Float(none)).Must() == -0.625)
    Assert(!(try layers.Pick("c", 2).Bool(none)).Must())
    Assert((try layers.Pick("d", 3).String(a, none)).Must() == "d")
    Assert(layers.Origin("d").line == 5)
    Assert(layers.Origin("a").source == Source.Environment)
    Assert(layers.Origin("c").source == Source.CommandLine)
    Assert(layers.Origin("missing").source == Source.Defaults)
}
