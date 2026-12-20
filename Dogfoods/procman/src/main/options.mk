// Why: flags and environment variables set the same things, and must be
// checked once.
//
// What: Options, Preferences, Config and Configure.
//
// How: the command line, environment and TOML layer resolve once.

import config
import config.toml
import std.cli
import std.log

/// Command arguments and explicitly supplied overrides.
struct Options {
    /// Show this help
    export help: bool
    /// Read settings from a TOML file
    export config: ?str
    /// Print each setting's source and exit
    export show_sources: bool
    /// The Procfile to read (default $PROCMAN_PROCFILE, else Procfile)
    export procfile: ?str
    /// The run directory (default $PROCMAN_RUN_DIR, else .procman)
    export run_dir: ?str
    /// debug, info, warn or error (default $PROCMAN_LOG, else info)
    export log_level: ?str
    /// Stop every process after this many milliseconds
    export stop_after: ?int
    /// Serve the status port at this address, such as 127.0.0.1:0 (default $PROCMAN_STATUS)
    export status: ?str
    /// Status workers to run (default 2)
    export workers: ?int
    /// Let a request for /panic stop a status worker
    export status_debug: bool
    /// Print a table of every process when procman stops
    export summary: bool
    /// Bytes of output kept in memory for the summary (default 65536)
    export tail_memory: ?int
    /// Remove the run directory when start ends
    export clean: bool
    /// The command and its arguments
    export command: []str
}

gen cli.Args(Options)

/// What every command reads, with the defaults filled in.
struct Config {
    procfile: str
    run_dir: str
    level: log.Level
    stop_after: ?int
    status: ?str
    workers: int
    status_debug: bool
    summary: bool
    tail_memory: int
    clean: bool
    command: str
    args: []str
}

/// The usage text's first lines; the options follow from `Options.Usage`.
const Synopsis: str = """
    usage: procman [options] COMMAND [ARGS...]

    Commands:
      start [NAME...]   run the Procfile's processes (or the ones named) until they end or a signal comes
      run TASK [ARG...] run one task or process once, with ARGs added, and exit with its code
      check             read the Procfile and list its entries
      backends [NAME]   show compiled sandbox backends without applying a policy
      status [PATH...]  ask the status port of a running procman (paths: health, status)
      ps                print the state of each process from the run directory
      logs NAME         print the output of NAME's last run
      clean             remove the run directory
      demo PROGRAM ...  run a small demo program; `procman demo help` lists them
      help              show this help

    """

/// Process settings come from the named file, four explicit environment
/// variables and the value options. Command switches stay on the CLI.
struct Preferences {
    export procfile: str
    export run_dir: str
    /// config: oneof debug info warn error
    export log_level: str
    /// config: range 0 9223372036854
    export stop_after: ?int
    export status: ?str
    /// config: range 1 64
    export workers: int
    /// config: range 0 67108864
    export tail_memory: int
}

gen config.Settings(Preferences)

Configure(sys: &System, opts: &Options): WriteError!?Config from sys, opts {
    var file: ?toml.Value = none
    if path := opts.config {
        doc := config.Read(sys.arena, sys.io, path, toml.Limits.Default()) else e {
            match e {
                toml.Invalid(problem, line, column, ..) {
                    try sys.PrintErr("procman: {path}:{line}:{column}: {why}\n",
                        (path, line, column, why: problem.Message()))
                }
                _ { try sys.PrintErr("procman: {path}: {e}\n", (path, e)) }
            }
            return none
        }
        file = some(doc)
    }
    environment := [
        config.Bind.Text("log_level", sys.Env("PROCMAN_LOG")),
        config.Bind.Text("procfile", sys.Env("PROCMAN_PROCFILE")),
        config.Bind.Text("run_dir", sys.Env("PROCMAN_RUN_DIR")),
        config.Bind.Text("status", sys.Env("PROCMAN_STATUS")),
    ]
    arguments := [
        config.Bind.Text("log_level", opts.log_level),
        config.Bind.Text("procfile", opts.procfile),
        config.Bind.Text("run_dir", opts.run_dir),
        config.Bind.Text("status", opts.status),
        config.Bind.Int("workers", opts.workers),
        config.Bind.Int("tail_memory", opts.tail_memory),
        config.Bind.Int("stop_after", opts.stop_after),
    ]
    layers := config.Layers(
        file,
        environment: &environment,
        arguments: &arguments,
        unknown: config.Unknown.Reject,
    )
    defaults := Preferences(procfile: "Procfile", run_dir: ".procman", log_level: "info",
        workers: 2, tail_memory: 65536, stop_after: none, status: none)
    pref := Preferences.Resolve(sys.arena, &layers, &defaults) else e {
        match e {
            OutOfMemory { try sys.PrintErr("procman: out of memory\n") }
            config.Invalid(problem, source, field, line, column, ..) {
                name := Preferences.SettingName(field) else { "setting" }
                if source == config.Source.File {
                    path := opts.config.Must()
                    try sys.PrintErr("procman: {path}:{line}:{column}: {name}: {why}\n",
                        (path, line, column, name, why: problem.Message()))
                } else {
                    match name {
                        "log_level" { try sys.PrintErr("procman: --log-level takes debug, info, warn or error\n") }
                        "workers" { try sys.PrintErr("procman: --workers takes 1 to 64\n") }
                        "tail_memory" { try sys.PrintErr("procman: --tail-memory takes 0 to 67108864 bytes\n") }
                        "stop_after" { try sys.PrintErr("procman: --stop-after takes 0 to 9223372036854 milliseconds\n") }
                        _ { try sys.PrintErr(
                            "procman: {name}: {why}\n",
                            (name, why: problem.Message()),
                        ) }
                    }
                }
            }
        }
        return none
    }
    if opts.show_sources {
        var out := sys.Stdout()
        try layers.WriteSources(mut out, Preferences.SettingName)
    }
    level := match pref.log_level {
        "debug" { log.Level.Debug }
        "warn" { log.Level.Warn }
        "error" { log.Level.Error }
        _ { log.Level.Info }
    }
    command := if opts.command.Len() > 0 { opts.command[0] } else { "help" }
    rest := if opts.command.Len() > 0 { opts.command[1..] } else { opts.command }
    return some(Config(
        procfile: pref.procfile,
        run_dir: pref.run_dir,
        level,
        stop_after: pref.stop_after,
        status: pref.status,
        workers: pref.workers,
        status_debug: opts.status_debug,
        summary: opts.summary,
        tail_memory: pref.tail_memory,
        clean: opts.clean,
        command,
        args: rest,
    ))
}
