// Why: a bank export can arrive on another machine with a different
// language, amount policy or resource budget. Every override is explicit.
//
// What: Options describes the command, Settings the four layers of values.
//
// How: the config Kit validates the winning source once per setting. No
// file, environment value or command line has to use the other's syntax.

import std.cli
import config
import config.toml

struct Options {
    /// Print usage and exit
    export help: bool
    /// Load an explicit TOML file
    export config: ?str
    /// Print the source of every setting and exit
    export show_sources: bool
    /// Path of the single-process SQLite file
    export db: ?str
    /// Statement locale (en-US, de-DE, fr-FR or ja-JP)
    export locale: ?str
    /// exact, half_even or half_away
    export rounding: ?str
    /// Maximum number of records in an input file
    export max_rows: ?int
    /// Maximum UTF-8 bytes in one memo
    export max_memo: ?int
    /// Limit for live application arena bytes
    export memory: ?int
    /// Receipt, statement, balances, export or audit after import (lowercase)
    export output: ?str
    /// Simulate loss of power after this many input records
    export after: ?int
    /// Command and optional file
    export args: []str
}

gen cli.Args(Options)

struct Settings {
    /// config: nonempty
    export db: str
    /// config: oneof en-US de-DE fr-FR ja-JP
    export locale: str
    /// config: oneof exact half_even half_away
    export rounding: str
    /// config: range 1 1000000
    export max_rows: int
    /// config: range 0 2048
    export max_memo: int
    /// config: range 4096 67108864
    export memory: int
}

gen config.Settings(Settings)

Settings.Default(): Settings {
    return Settings(
        db: "ledger.db",
        locale: "en-US",
        rounding: "exact",
        max_rows: 100000,
        max_memo: 1024,
        memory: 4 * 1024 * 1024,
    )
}

Configure(sys: &System, opts: &Options): WriteError!?Settings from sys {
    var file: ?toml.Value = none
    if path := opts.config {
        root := config.Read(sys.arena, sys.io, path, toml.Limits.Default()) else e {
            match e {
                toml.Invalid(problem, line, column, ..) {
                    try sys.PrintErr("ledger: {path}:{line}:{column}: {why}\n",
                        (path, line, column, why: problem.Message()))
                }
                _ { try sys.PrintErr("ledger: {path}: {e}\n", (path, e)) }
            }
            return none
        }
        file = some(root)
    }
    env := [
        config.Bind.Text("db", sys.Env("LEDGER_DB")),
        config.Bind.Text("locale", sys.Env("LEDGER_LOCALE")),
        config.Bind.Text("rounding", sys.Env("LEDGER_ROUNDING")),
        config.Bind.Text("max_rows", sys.Env("LEDGER_MAX_ROWS")),
        config.Bind.Text("max_memo", sys.Env("LEDGER_MAX_MEMO")),
        config.Bind.Text("memory", sys.Env("LEDGER_MEMORY")),
    ]
    args := [
        config.Bind.Text("db", opts.db),
        config.Bind.Text("locale", opts.locale),
        config.Bind.Text("rounding", opts.rounding),
        config.Bind.Int("max_rows", opts.max_rows),
        config.Bind.Int("max_memo", opts.max_memo),
        config.Bind.Int("memory", opts.memory),
    ]
    layers := config.Layers(
        file,
        environment: &env,
        arguments: &args,
        unknown: config.Unknown.Reject,
    )
    defaults := Settings.Default()
    settings := Settings.Resolve(sys.arena, &layers, &defaults) else e {
        match e {
            OutOfMemory { try sys.PrintErr("ledger: settings allocation failed\n") }
            config.Invalid(problem, source, field, line, column, ..) {
                key := Settings.SettingName(field) else { "setting" }
                if source == config.Source.File {
                    path := opts.config.Must()
                    try sys.PrintErr("ledger: {path}:{line}:{column}: {key}: {why}\n",
                        (path, line, column, key, why: problem.Message()))
                } else {
                    try sys.PrintErr("ledger: {layer} {key}: {why}\n",
                        (layer: source.Name(), key, why: problem.Message()))
                }
            }
        }
        return none
    }
    if opts.show_sources {
        var out := sys.Stdout()
        try layers.WriteSources(mut out, Settings.SettingName)
    }
    return some(settings)
}
