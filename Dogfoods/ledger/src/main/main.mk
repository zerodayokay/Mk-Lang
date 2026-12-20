// Why: imports, reports and recovery drills must agree on the database
// schema and the limits they impose on a statement.
//
// What: command dispatch, allocation budget and exit status.
//
// How: resolve settings before opening files, reserve an arena with a hard
// limit for the command, and close all handles before reporting errors.

import std.fs
import std.mem
import sqlite
import sql

const Usage = """
    usage: ledger [options] import FILE
           ledger [options] statement | balances | export | audit
           ledger [options] reconcile EXPECTED.csv
           ledger [options] rehearse FILE --after N

    Import one CSV file atomically. Replay identical rows without writing.
    Statement lists account balances. Export writes JSON Lines in id order.
    Balances writes sorted CSV. Reconcile compares it with an expected sheet.
    Audit checks the stored amounts, schema and both legs of every transfer.
    Rehearse uses a simulated disk and leaves the configured database alone.

    """

error Discrepancy(total: int)
error UsageError
error DrillFailed(reason: str)
type Error = StorageError | Rejected | ReadError | WriteError | fs.Error | UsageError | DrillFailed | Discrepancy

export Main(sys: &System): int {
    return Run(sys) else { 1 }
}

Run(sys: &System): WriteError!int {
    opts := Options.Parse(sys.arena, sys.args[1..]) else {
        try sys.PrintErr("ledger: invalid arguments, try --help\n")
        return 2
    }
    if opts.help {
        var w := sys.Stdout()
        try w.Str(Usage)
        try Options.Usage(mut w)
        return 0
    }
    cfg := (try Configure(sys, &opts)) else return 2
    if opts.show_sources { return 0 }
    cmd := Args(&opts) else {
        try sys.PrintErr(Usage)
        return 2
    }
    limit := mem.Limit.New(sys.heap.Alloc(), cfg.memory)
    var out := sys.Stdout()
    Execute(sys, &limit, &cmd, &cfg, mut out) else e {
        match e {
            Rejected(line, reason) {
                try sys.PrintErr("ledger: line {line}: {reason}\n", (line, reason))
                return 3
            }
            Discrepancy(total) {
                try sys.PrintErr("ledger: {total} balance differences\n", (total))
                return 4
            }
            Damaged(reason) { try sys.PrintErr("ledger: {reason}\n", (reason)) }
            DrillFailed(reason) { try sys.PrintErr("ledger: {reason}\n", (reason)) }
            OutOfMemory { try sys.PrintErr("ledger: out of memory\n") }
            sql.Conflict(
                reason,
                index,
            ) { try sys.PrintErr("ledger: migration {index}: {reason}\n", (index, reason)) }
            _ { try sys.PrintErr("ledger: {e}\n", (e)) }
        }
        return 1
    }
    return 0
}

struct Command {
    name: str
    file: str
    after: int
    output: str
}

Args(opts: &Options): UsageError!Command from opts {
    if opts.args.Len() == 0 { fail UsageError }
    name := opts.args[0]
    if name != "rehearse" && opts.after.IsSome() { fail UsageError }
    if name != "import" && opts.output.IsSome() { fail UsageError }
    if name == "import" || name == "rehearse" || name == "reconcile" {
        if opts.args.Len() != 2 { fail UsageError }
        after := opts.after else { 0 }
        if name == "rehearse" && after < 1 { fail UsageError }
        output := opts.output else { "receipt" }
        if output != "receipt" && output != "export" && output != "statement" && output != "balances" && output != "audit" {
            fail UsageError
        }
        return Command(name, file: opts.args[1], after, output)
    }
    if opts.args.Len() != 1 || (name != "statement" && name != "export" && name != "balances" && name != "audit") {
        fail UsageError
    }
    return Command(name, file: "", after: 0, output: name)
}

Execute(
    sys: &System,
    limit: &mem.Limit,
    cmd: &Command,
    cfg: &Settings,
    out: mut Writer,
): Error!void {
    var a := try Arena.NewIn(limit.Alloc())
    defer a.Free()
    io := sys.io
    if cmd.name == "rehearse" {
        try Rehearse(sys, &a, cfg, cmd.file, cmd.after, out)
        return
    }
    if cmd.name == "import" {
        var file := try fs.Open(io, cmd.file)
        onerr file.Abandon()
        db := try sqlite.Open(&a, io, cfg.db)
        defer db.Close()
        try ConfigureWriter(&a, io, &db)
        try db.BeginImmediate(io)
        onerr db.RollbackOpen()
        receipt := try StageFile(&a, io, &db, io, mut file, cfg, 0)
        try file.Close(io)
        try db.Commit(io)
        if cmd.output == "receipt" {
            try receipt.Write(out)
            return
        }
        try Output(&a, io, &db, cfg, cmd.output, out)
        return
    }
    db := try sqlite.OpenReadOnly(&a, io, cfg.db)
    defer db.Close()
    try db.Begin(io)
    defer db.RollbackOpen()
    try CheckVersion(&a, io, &db)
    if cmd.name == "reconcile" {
        var f := try fs.Open(io, cmd.file)
        onerr f.Abandon()
        input_buf := try a.BytesUninit(8192)
        var reader := f.Reader(io, input_buf)
        differences := try Reconcile(&a, io, &db, mut reader, out)
        try f.Close(io)
        if differences != 0 { fail Discrepancy(total: differences) }
        return
    }
    try Output(&a, io, &db, cfg, cmd.name, out)
}
