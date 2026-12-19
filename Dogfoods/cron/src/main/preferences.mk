// Why: scheduled jobs and simulations should resolve limits and paths
// consistently before they read a crontab or start a process.
//
// What: Preferences, Configure and source-aware error reporting.
//
// How: only the declared file keys and environment names participate.
// The generated decoder validates the selected values and owns strings
// in the application arena. Duration and zone semantics stay in cron.

import config
import config.toml

struct Preferences {
    export lock: str
    export log: str
    /// A job's pipe holds one of the process's blocking threads.
    /// config: range 1 48
    export max_jobs: int
    /// config: range 0 9223372036854775807
    export max_memory: ?int
    /// config: range 1 3660
    export days: int
    /// config: range 0 9223372036854775807
    export seed: int
    /// config: range 1 10000
    export count: int
}

gen config.Settings(Preferences)

Configure(sys: &System, opts: &Options): WriteError!?Preferences from sys {
    var file: ?toml.Value = none
    if path := opts.config {
        doc := config.Read(sys.arena, sys.io, path, toml.Limits.Default()) else e {
            match e {
                toml.Invalid(problem, line, column, ..) {
                    try sys.PrintErr("cron: {path}:{line}:{column}: {why}\n",
                        (path, line, column, why: problem.Message()))
                }
                _ { try sys.PrintErr("cron: {path}: {e}\n", (path, e)) }
            }
            return none
        }
        file = some(doc)
    }
    environment := [
        config.Bind.Text("lock", sys.Env("CRON_LOCK")),
        config.Bind.Text("log", sys.Env("CRON_LOG")),
        config.Bind.Text("max_jobs", sys.Env("CRON_MAX_JOBS")),
        config.Bind.Text("max_memory", sys.Env("CRON_MAX_MEMORY")),
    ]
    arguments := [
        config.Bind.Text("lock", opts.lock),
        config.Bind.Text("log", opts.log),
        config.Bind.Int("max_jobs", opts.max_jobs),
        config.Bind.Int("max_memory", opts.max_memory),
        config.Bind.Int("days", opts.days),
        config.Bind.Int("seed", opts.seed),
        config.Bind.Int("count", opts.count),
    ]
    layers := config.Layers(file, environment: &environment, arguments: &arguments,
        unknown: config.Unknown.Reject)
    defaults := Preferences(lock: "cron.lock", log: "cron.log", max_jobs: 16, max_memory: none,
        days: 365, seed: 1, count: 5)
    pref := Preferences.Resolve(sys.arena, &layers, &defaults) else e {
        match e {
            OutOfMemory { try sys.PrintErr("cron: out of memory\n") }
            config.Invalid(problem, source, field, line, column, ..) {
                name := Preferences.SettingName(field) else { "setting" }
                if source == config.Source.File {
                    path := opts.config.Must()
                    try sys.PrintErr("cron: {path}:{line}:{column}: {name}: {why}\n",
                        (path, line, column, name, why: problem.Message()))
                } else if source == config.Source.CommandLine {
                    match name {
                        "max_jobs" { try sys.PrintErr("cron: --max-jobs is from 1 to 48\n") }
                        "max_memory" { try sys.PrintErr("cron: --max-memory is a number of bytes\n") }
                        "days" { try sys.PrintErr("cron: --days is from 1 to 3660\n") }
                        "count" { try sys.PrintErr("cron: --count is from 1 to 10000\n") }
                        "seed" { try sys.PrintErr("cron: --seed must be nonnegative\n") }
                        _ { try sys.PrintErr(
                            "cron: {name}: {why}\n",
                            (name, why: problem.Message()),
                        ) }
                    }
                } else {
                    try sys.PrintErr("cron: {layer} {name}: {why}\n",
                        (layer: source.Name(), name, why: problem.Message()))
                }
            }
        }
        return none
    }
    if opts.show_sources {
        var out := sys.Stdout()
        try layers.WriteSources(mut out, Preferences.SettingName)
    }
    return some(pref)
}
