# sqlitenative

SQLite's own Windows and Linux file layer for the [sqlite](../sqlite/README.md) kit. Use it when another process opens the same database. The connection you get is the sqlite kit's `Db`, so nothing else in your program changes.

The sqlite kit's default layer sends every file operation through `Io`. That makes it testable under `std.sim`, but its locks hold only inside one process. The native layer takes the operating system's file locks and is not visible to a simulation. You choose per database file.

**Never have one file open through both layers at once**, in one program or in several. They do not see each other's locks, so both can hold the write lock and accepted writes are lost. Within one program the second open fails with `Misuse`. That check does not see an `ATTACH` on a connection of this layer, a second name of the file such as a link, or another process. On Linux, do not open the file with `std.fs` either while a connection of this layer has it, not even to read it: closing it drops the connection's locks. Copy it with `Db.BackupTo`.

## Install

Add both kits from the toolchain's `kits/` directory:

```sh
mk install --kit sqlite
mk install --kit sqlitenative
```

Or declare them in `pkg.mk`:

```mk
const Package = pkg.Package(
    name: "notes",
    mk: "0.16",
    bins: [pkg.Bin(name: "notes", root: "src", subsystem: "console")],
    deps: [
        pkg.Dep(name: "sqlite", kit: "sqlite"),
        pkg.Dep(name: "sqlitenative", kit: "sqlitenative"),
    ],
)
```

## Quick start

```mk
import sqlite
import sqlitenative

export Main(sys: &System): sqlite.Error|WriteError!void {
    var arena := try Arena.New(sys.heap)
    defer arena.Free()

    db := try sqlitenative.Open(&arena, sys.io, "notes.db")
    defer db.Close()
    try db.SetBusyTimeout(sys.io, 5_000)
    try db.Exec(
        sys.io,
        "CREATE TABLE IF NOT EXISTS notes(id INTEGER PRIMARY KEY, body TEXT NOT NULL)",
    )

    var q := try db.Prepare(&arena, sys.io, "SELECT count(*) FROM notes")
    defer q.Close()
    if try q.Step(sys.io) {
        try sys.Print("{n} notes\n", (n: q.Int(0)))
    }
}
```

## API

| Name | Meaning |
|---|---|
| `Open(a, io, path): sqlite.Error!sqlite.Db` | Opens for reading and writing, and creates the file when missing |
| `OpenExisting(a, io, path): sqlite.Error!sqlite.Db` | Opens an existing file for reading and writing |
| `OpenReadOnly(a, io, path): sqlite.Error!sqlite.Db` | Opens an existing file. No statement can write it |
| `Vfs: str` | The layer's name, `"native"`, for `sqlite.OpenVfs` |
| `Register(): sqlite.Error!void` | Adds the layer to the program's SQLite. The opens above do this themselves |

The caller owns the returned `Db` and ends it with `Close`. The arena must outlive it. A missing file fails with `Sqlite(14)` from `OpenExisting` and `OpenReadOnly`. `io` must be the native one: a simulated or recorded `Io` fails with `Misuse`, because the layer's file work would escape it.

## What a commit flushes

The journal mode and `PRAGMA synchronous` decide whether a power cut can undo a commit that has returned. On Windows, `DELETE` never flushes the deletion of its journal, even with `EXTRA`, so use `TRUNCATE` or `WAL` with `FULL` for a commit that must last. [What a commit flushes](../../doc/std/sqlite.md#what-a-commit-flushes) has the table for every mode. `Db.Settings` reads back the mode in force.

The tests end a process at every file operation of a commit and check the database that is left. That does not test a power cut: the system still holds every write of a process that ended.

## Platforms and limits

- **Targets**: `x86_64-windows`, `x86_64-linux` and `aarch64-linux`.
- **Windows**: links only to `kernel32.dll` and needs no Windows SDK. A database path may have 251 UTF-16 units after it is made absolute, so that its `-journal` file still fits Windows' limit. A longer path fails with `Sqlite(14)` before any file is created, unless it starts with `\\?\`.
- **Linux**: the program becomes dynamically linked to `libc.so.6` and `libm.so.6`, glibc 2.34 or newer. The sqlite kit alone keeps a static program.
- **WAL on Windows**: SQLite is built without structured exception handling, so a read error in the memory-mapped `-shm` file ends the process. Keep a WAL database on a local disk.
- **Build**: SQLite's source is compiled a second time for the file layer, and the compiler drops all but that part. The two parts share one set of mutexes and one allocator.

Run the tests from `kits/sqlitenative` with `mk test`.
