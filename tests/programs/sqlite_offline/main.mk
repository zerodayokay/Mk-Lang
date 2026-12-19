// Why: show the whole lifecycle of a local searchable expense register.
// What: an add and find command over a durable database.
// How: check arguments before opening, migrate under a writer lease,
// and keep the search statement inside its reader lease.

import sqlite
import sql

gen sql.SQLiteMigrations(sqlite.Db, sqlite.Error)

const Usage = """
    usage: register DB add REF CENTS MEMO
           register DB find FTS5-QUERY

    """

error BadInput
error Oversize
type Error = sqlite.Error | sql.MigrationError | sql.Mismatch | WriteError | BadInput | Oversize

export Main(sys: &System): int {
    Run(sys) else e {
        match e {
            BadInput {
                sys.PrintErr(Usage) else {}
                return 2
            }
            _ { sys.PrintErr("register: {e}\n", (e)) else {} }
        }
        return 1
    }
    return 0
}

Run(sys: &System): Error!void {
    args := sys.args
    if args.Len() < 4 { fail BadInput }
    var amount: i64 = 0
    if args[2] == "add" {
        if args.Len() != 6 || args[3].Len() == 0 || args[3].Len() > 64 || args[5].Len() > 4096 {
            fail BadInput
        }
        amount = args[4].ParseInt() else fail BadInput
    } else if args[2] != "find" || args.Len() != 4 || args[3].Len() > 4096 {
        fail BadInput
    }
    a := sys.arena
    io := sys.io
    try sqlite.Initialize()
    options := Options()
    pool := try sqlite.WalPool.Open(sys.heap, a, io, args[1], &options)
    defer pool.Close()
    {
        w := try pool.Writer(io)
        defer w.Release()
        _ = try MigrateSQLite(a, io, w.Db(), &Plan)
        if args[2] == "add" {
            try Add(a, io, w.Db(), args[3], amount, args[5])
            try sys.Print("saved {ref}\n", (ref: args[3]))
            return
        }
    }
    reader := try pool.Reader(io)
    defer reader.Release()
    var out := sys.Stdout()
    _ = try Find(a, io, reader.Db(), args[3], mut out)
}
