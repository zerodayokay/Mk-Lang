// Why: the same worker package can run on machines with different OS
// interfaces. An operator needs to see what a build can request.
//
// What: procman backends [NAME], a build inventory and a single check.
//
// How: ask the sandbox Kit about the compiled target. No probe, process
// creation or policy change is part of this command.

import sandbox

Backends(sys: &System, cfg: &Config): WriteError!int {
    names := ["job", "token", "mitigation", "landlock", "seccomp", "seatbelt", "appcontainer"]
    features := [
        sandbox.Facility.Job,
        sandbox.Facility.Token,
        sandbox.Facility.Mitigation,
        sandbox.Facility.Landlock,
        sandbox.Facility.Seccomp,
        sandbox.Facility.Seatbelt,
        sandbox.Facility.AppContainer,
    ]
    if cfg.args.Len() > 1 {
        try sys.PrintErr("usage: procman backends [NAME]\n")
        return 2
    }
    for i, name in names {
        if cfg.args.Len() == 1 && cfg.args[0] != name { continue }
        built := sandbox.Current.Supports(features[i])
        status := if built { "compiled" } else { "unsupported" }
        try sys.Print("{name} {status}\n", (name, status))
        if cfg.args.Len() == 1 { return if built { 0 } else { 1 } }
    }
    if cfg.args.Len() != 0 {
        try sys.PrintErr("procman: unknown sandbox backend `{name}`\n", (name: cfg.args[0]))
        return 2
    }
    return 0
}
