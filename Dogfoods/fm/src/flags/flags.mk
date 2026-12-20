// Why: both the UI and batch commands share the same numeric limits.
// What: the commands, count bounds and defaults used by fm.
// How: std.cli checks these constants while it generates Args.Parse.

import std.cli

const Names: []str = [
    "ls", "view", "cp", "mv", "rm", "mkdir", "link",
    "stat", "touch", "du", "pwd", "batch", "selftest",
]

const MaxCount = 2147483647

export const Rules: []cli.Option = [
    cli.Option(field: "command", command: true, choices: some(Names), ..zero),
    cli.Option(field: "options", group: some("listing"), ..zero),
    cli.Option(field: "completions", group: some("listing"), ..zero),
    cli.Option(field: "depth", min: some(0), max: some(MaxCount), ..zero),
    cli.Option(field: "width", min: some(0), max: some(MaxCount), fallback: some("80"), ..zero),
    cli.Option(field: "mem", min: some(0), max: some(MaxCount), ..zero),
    cli.Option(field: "timeout", min: some(0), max: some(MaxCount), ..zero),
    cli.Option(field: "seed", min: some(0), max: some(MaxCount), fallback: some("0"), ..zero),
    cli.Option(field: "zone", fallback: some("local"), ..zero),
]
