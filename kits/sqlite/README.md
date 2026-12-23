# sqlite

Embedded multi-thread WAL SQLite kit for Mk (`SQLITE_THREADSAFE=2`, `runtime.Blocking` disk execution, and 100% `Io`-routed VFS with deterministic `std.sim` ACID crash recovery). Bundles the public-domain SQLite 3.54.1 C amalgamation with FTS5 full-text search behind a safe, linear-handle API so consumer packages need zero `c_sources`, zero `c_imports`, and zero `unsafe_modules`.

## Install

Add `sqlite` offline from the toolchain's `kits/` directory:

```sh
mk install --kit sqlite
```

Or declare it in `pkg.mk`:

```mk
const Package = pkg.Package(
    name: "notes",
    mk: "0.14",
    bins: [pkg.Bin(name: "notes", root: "src", subsystem: "console")],
    deps: [pkg.Dep(name: "sqlite", kit: "sqlite")],
)
```

Then `import sqlite` in any module of your package. First-party kits require no `unsafe_deps` grant in your manifest. See the [kits guide](../../doc/kits.md) for `MK_KITS`, local `replace` overrides, and `mk vendor` offline builds.

## Quick start

### Single connection & prepared statements

```mk
import sqlite

export Main(sys: &System): sqlite.Error|WriteError!void {
    var arena := try Arena.New(sys.heap)
    defer arena.Free()

    // Db and Stmt are linear: defer Close guarantees zero leaked handles
    db := try sqlite.Open(&arena, sys.io, ":memory:")
    defer db.Close()

    try db.Exec(sys.io, "CREATE TABLE notes(id INTEGER PRIMARY KEY, body TEXT NOT NULL)")

    {
        var ins := try db.Prepare(&arena, sys.io, "INSERT INTO notes(body) VALUES (?1)")
        defer ins.Close()
        try ins.BindText(1, "hello from sqlite kit")
        _ = try ins.Step(sys.io)
    }

    var q := try db.Prepare(&arena, sys.io, "SELECT id, body FROM notes")
    defer q.Close()
    for try q.Step(sys.io) {
        try sys.Print("{id}: {body}\n", (id: q.Int(0), body: q.Str(1)))
    }
}
```

### Concurrent WAL pool

```mk
import sqlite

OpenPool(sys: &System, path: str): sqlite.Error!void {
    var arena := try Arena.New(sys.heap)
    defer arena.Free()

    opts := sqlite.DefaultWalOptions
    pool := try sqlite.OpenWalPool(sys.heap, &arena, sys.io, path, &opts)
    defer pool.Close()

    {
        w := try pool.Writer(sys.io)
        defer w.Release()
        try w.Db().Exec(sys.io, "CREATE TABLE IF NOT EXISTS kv(k TEXT PRIMARY KEY, v INTEGER)")
    }

    r := try pool.Reader(sys.io)
    defer r.Release()
    var st := try r.Db().Prepare(&arena, sys.io, "SELECT count(*) FROM kv")
    defer st.Close()
    if try st.Step(sys.io) {
        _ = st.Int(0)
    }
}
```

## Upgrade and search a local register

The [expense register](../../tests/programs/sqlite_offline) uses a writer,
one read-only lease and the [sql Kit](../sql/README.md). From the checkout
with `MK_KITS` pointing at `kits/` or a compiler beside it, build and run

```sh
mk build --bin register -o register tests/programs/sqlite_offline
./register expenses.db add T-17 -480 "train ticket"
./register expenses.db add T-03 -750 "train pass"
./register expenses.db find train
```

The last command prints the matches in reference order, with tabs between
the reference, amount in cents and memo.

```text
T-03	-750	train pass
T-17	-480	train ticket
```

Use one process at a time per file. Opening the register applies any
pending schema changes in one immediate transaction. The first change
creates the table. The second builds a full-text index over existing
rows and adds a trigger for future inserts. The example is append-only.
Duplicate references fail. Bindings handle apostrophes in user data.
`find` accepts an FTS5 query, which can itself contain FTS5 operators.

Search returns up to 100 hits. Each row has a 4,160-byte text budget.
`StepRow` checks that budget before copying data. The application resets
its row arena after printing each hit. The budget covers the copied text.
SQLite's page cache, temporary sorting and index storage are separate.
Close the search statement before releasing its lease. Never reset the
statement arena while the statement is live.

`Initialize()` installs Mk's callbacks once. Call it before an extension
that would initialize SQLite independently. Ordinary `Open` calls do it
automatically. `IsInterrupted(e)` recognizes an explicit interrupt or a
connection time or instruction limit. `IsCanceled(e)` recognizes task
cancellation. Both helpers take constant time and allocate nothing.

## Core API

`kits/sqlite` re-exports the complete safe [`std.db.sqlite`](../../doc/std/sqlite.md) API plus error-inspection helpers:

| Category | Exports |
|---|---|
| **Entry points** | `Initialize()`, `Open(a, io, path)`, `OpenReadOnly(a, io, path)`, `OpenVfs(a, io, path, access, vfs)`, `OpenWalPool(h, a, io, path, &opts)` |
| **Linear handles** | `Db` (`Exec`, `Prepare`, `Begin`, `BeginImmediate`, `Commit`, `Rollback`, `BeginTx`, `Settings`, `BackupTo`, `EnableWal`, `SetBusyTimeout`, `Interrupt`, `SetTimeLimit`, `SetStepLimit`, `Changes`, `LastInsertRowId`, `Close`, `TryClose`), `Tx` (`Commit`, `Rollback`, `Abandon`, `State`, `IsOpen`), `Stmt` (`Bind*`, `ClearBindings`, `Step`, `StepRow`, `Int`, `Float`, `Str`, `Blob`, `ExactInt`, `ExactFloat`, `ExactStr`, `ExactBlob`, `IsNull`, `ColumnCount`, `ColumnName`, `ColumnType`, `ReadRow`, `Reset`, `Close`), `WalConn` (`Db`, `Release`) |
| **WAL pooling** | `WalPool` (`Writer`, `Reader`, `Close`), `WalOptions`, `DefaultWalOptions` (4 readers, `SyncMode.Normal`, 5000 ms busy timeout, `foreign_keys` enabled), `SyncMode` |
| **Settings & backup** | `Settings`, `JournalMode`, `SyncLevel`, `TxKind`, `TxState`, `Access`, `BackupOptions`, `DefaultBackupOptions` (256 pages a step, 16 restarts) |
| **Values & rows** | `ValueKind`, `ColumnValue`, `RowStep` (`Done`, `Row`, `TooLarge`) |
| **Errors & helpers** | `Error`, `Sqlite(code)`, `Busy`, `Misuse`, `Interrupted`, `IsInterrupted(e)`, `ErrorCode(e): ?i32`, `IsBusy(e)`, `IsMisuse(e)`, `IsOutOfMemory(e)`, `IsCanceled(e)`, `WrongType`, `AnyError` (`Error` with what the exact reads and `BackupTo` add), `AsError(e)`, `AsWrongType(e)` |

See [`doc/std/sqlite.md`](../../doc/std/sqlite.md) for full method signatures, row byte-budget reads (`Stmt.StepRow`), cancellation and query interruption (`Db.Interrupt`, `SetTimeLimit`, `SetStepLimit`), and WAL concurrency details.

## Testing & platform notes

- **Bundled SQLite configuration**: compiles `csrc/sqlite3.c` (SQLite 3.54.1) with `-DSQLITE_OS_OTHER=1`, `-DSQLITE_THREADSAFE=2`, `-DSQLITE_ENABLE_FTS5`, `-DSQLITE_TEMP_STORE=3`, and Mk's `sqlite3_mutex_methods`, executing disk I/O off the task carrier via `runtime.Blocking`.
- **Full-text search (FTS5)**: `CREATE VIRTUAL TABLE ... USING fts5(...)`, `MATCH`, and `bm25()` work out of the box with no extra flags.
- **Deterministic `std.sim` ACID crash recovery**: every file operation, directory sync, wall-clock read, randomness draw, sleep, file lock, and WAL shared-memory lock routes through Mk's `Io` VFS. Under `std.sim`, identical seeds produce bit-identical database files and `sm.Restart()` cuts power to unsynced pages so SQLite's real WAL/journal crash-recovery path runs deterministically without touching the host disk.
- **Locking scope**: VFS file locks and WAL shared memory are in-process per world; open a database file from one OS process at a time. The [sqlitenative](../sqlitenative/README.md) kit adds SQLite's own file layer for a database that several processes open. Never have one file open through both layers at once.
- Supported targets: `x86_64-windows`, `x86_64-linux`, `aarch64-linux`, `aarch64-macos`. Run the kit's test suite from `kits/sqlite`:

```sh
mk test
```
