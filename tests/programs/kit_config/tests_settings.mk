// Why: false, zero and an empty override can all carry intent. Invalid
// input should point to its source without displaying the supplied text.
//
// What: generated loading, provenance, independent results and diagnostics.
//
// How: vary a file and two explicit lists, release all input storage and
// check the typed values. Exercise the same schema on invalid settings.

import config
import config.toml

struct Service {
    /// config: range 1 64
    export workers: int
    /// config: oneof info debug warn
    export level: str
    /// config: nonempty
    export name: str
    export listen: ?str
    export enabled: bool
    export factor: f64
}

gen config.Settings(Service)

Service.Default(): Service {
    return Service(
        workers: 2,
        level: "info",
        name: "local",
        listen: none,
        enabled: true,
        factor: 1.0,
    )
}

test "Config layers preserve false and empty and validate only the winner" (sys: &System) {
    a := sys.arena
    var temporary := try Arena.New(sys.heap)
    defer temporary.Free()
    defaults := Service.Default()
    table := try toml.Parse(
        &temporary,
        "workers = 8\nlevel = 'warn'\nname = 'west'\nfactor = 1.25\n",
        toml.Limits.Default(),
    )
    env := [
        config.Bind.Text("workers", some("bad")),
        config.Bind.Text("level", some("debug")),
        config.Bind.Text("enabled", some("false")),
    ]
    args := [
        config.Bind.Int("workers", some(4)),
        config.Bind.Text("listen", some("")),
        config.Bind.Text("name", none),
    ]
    layers := config.Layers(
        file: some(table),
        environment: &env,
        arguments: &args,
        unknown: config.Unknown.Reject,
    )
    cfg := try Service.Resolve(a, &layers, &defaults)
    Assert(layers.Origin("level").source == config.Source.Environment)
    Assert(layers.Origin("workers").source == config.Source.CommandLine)
    at := layers.Origin("name")
    Assert(at.source == config.Source.File && at.line == 3 && at.column == 8)
    Assert(layers.Origin("other").source == config.Source.Defaults)
    temporary.Reset()
    Assert(cfg.name == "west" && cfg.level == "debug" && cfg.workers == 4)
    Assert(cfg.listen.Must() == "" && !cfg.enabled && cfg.factor == 1.25)
    Assert(Service.SettingName(0).Must() == "workers")
    Assert(Service.SettingName(-1).IsNone())
}

struct Limits {
    /// config: required
    /// config: range -10 20
    export count: ?int
    export strict: ?bool
    export ratio: ?f64
}

gen config.Settings(Limits)

test "Config diagnostics locate defaults, file, environment and command line" (sys: &System) {
    a := sys.arena
    var layers := config.Layers.Empty()
    var defaults := Service.Default()
    plain := try Service.Resolve(a, &layers, &defaults)
    Assert(plain.name == "local" && plain.enabled && plain.listen.IsNone())
    defaults.level = "verbose"
    match Service.Resolve(a, &layers, &defaults) {
        ok(_) { Assert(false) }
        err(config.Invalid(problem, source, field, ..)) {
            Assert(problem == config.Problem.Choice && source == config.Source.Defaults && field == 1)
        }
        err(OutOfMemory) { fail OutOfMemory }
    }
    defaults = Service.Default()
    for (text, problem) in [
        (text: "65", problem: config.Problem.Range),
        (text: "'3'", problem: config.Problem.Type),
        (text: "2.0", problem: config.Problem.Type),
        (text: "false", problem: config.Problem.Type),
    ] {
        doc := try toml.Parse(
            a,
            try a.Fmt("# row\r\n workers = {text}", (text)),
            toml.Limits.Default(),
        )
        layers.file = some(doc)
        match Service.Resolve(a, &layers, &defaults) {
            ok(_) { Assert(false) }
            err(config.Invalid(problem: p, source, field, line, column, ..)) {
                Assert(p == problem && source == config.Source.File && field == 0)
                Assert(line == 2 && column == 12)
            }
            err(OutOfMemory) { fail OutOfMemory }
        }
    }
    layers.file = none
    env := [config.Bind.Text("level", none), config.Bind.Text("name", some(""))]
    layers.environment = &env
    match Service.Resolve(a, &layers, &defaults) {
        ok(_) { Assert(false) }
        err(config.Invalid(problem, source, index, ..)) {
            Assert(problem == config.Problem.Empty && source == config.Source.Environment && index == 1)
        }
        err(OutOfMemory) { fail OutOfMemory }
    }
    args := [config.Bind.Text("name", some("override")), config.Bind.Text("enabled", some("1"))]
    layers.arguments = &args
    match Service.Resolve(a, &layers, &defaults) {
        ok(_) { Assert(false) }
        err(config.Invalid(problem, source, index, ..)) {
            Assert(problem == config.Problem.Type && source == config.Source.CommandLine && index == 1)
        }
        err(OutOfMemory) { fail OutOfMemory }
    }
}

test "Config handles unknown fields and duplicate bindings explicitly" (sys: &System) {
    a := sys.arena
    doc := try toml.Parse(a, "name='east'\n  extra = 3\n", toml.Limits.Default())
    defaults := Service.Default()
    var layers := config.Layers.Empty()
    layers.file = some(doc)
    match Service.Resolve(a, &layers, &defaults) {
        ok(_) { Assert(false) }
        err(config.Invalid(problem, field, line, column, ..)) {
            Assert(problem == config.Problem.UnknownKey && field == -1 && line == 2 && column == 3)
        }
        err(OutOfMemory) { fail OutOfMemory }
    }
    layers.unknown = config.Unknown.Ignore
    Assert((try Service.Resolve(a, &layers, &defaults)).name == "east")
    args := [config.Bind.Int("workers", some(1)), config.Bind.Int("workers", some(2))]
    layers.arguments = &args
    match Service.Resolve(a, &layers, &defaults) {
        ok(_) { Assert(false) }
        err(config.Invalid(problem, index, ..)) {
            Assert(problem == config.Problem.Duplicate && index == 1)
        }
        err(OutOfMemory) { fail OutOfMemory }
    }
}

test "Config numeric schema supports optionals and explicit requirements" (sys: &System) {
    a := sys.arena
    defaults := Limits(count: some(7), ratio: none, strict: none)
    var layers := config.Layers.Empty()
    match Limits.Resolve(a, &layers, &defaults) {
        ok(_) { Assert(false) }
        err(config.Invalid(problem, ..)) { Assert(problem == config.Problem.Required) }
        err(OutOfMemory) { fail OutOfMemory }
    }
    args := [
        config.Bind.Int("count", some(-10)),
        config.Bind.Float("ratio", some(0.0)),
        config.Bind.Bool("strict", some(false)),
    ]
    layers.arguments = &args
    cfg := try Limits.Resolve(a, &layers, &defaults)
    Assert(cfg.count.Must() == -10 && cfg.ratio.Must() == 0.0 && !cfg.strict.Must())
}
