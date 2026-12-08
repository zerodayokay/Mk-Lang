# `kits/sqlite`

Embedded multi-thread WAL SQLite kit for Mk (`SQLITE_THREADSAFE=2`, `runtime.Blocking` disk execution, and 100% `Io`-routed VFS with deterministic `std.sim` ACID crash recovery).

## Depend on it

From a toolchain with `kits/` or `MK_KITS`, add `sqlite` offline:

```sh
mk install --kit sqlite
```

That adds `pkg.Dep(name: "sqlite", kit: "sqlite")` to `pkg.mk`. Then `import sqlite`.

Consumer packages need zero `c_sources`, zero `c_imports`, and zero `unsafe_modules`.

## Capabilities

- **Multi-thread WAL SQLite (`SQLITE_THREADSAFE=2`):** bundles the public-domain SQLite 3.54.1 amalgamation in `csrc/` with Mk's `sqlite3_mutex_methods`, per-connection locks, and off-carrier `runtime.Blocking` execution via `std.db.sqlite`.
- **100% `Io`-routed version-2 VFS:** routes every file operation, directory sync, randomness draw, wall clock read, sleep, file lock, and WAL shared-memory lock through Mk's explicit `Io`, enabling deterministic `std.sim` power-loss recovery tests with zero host filesystem I/O.
- **Complete safe API (`sqlite.mk`, zero `unsafe`):** re-exports `Db`, `Stmt`, `WalPool`, `WalConn`, `WalOptions`, `DefaultWalOptions`, `ValueKind`, `SyncMode`, `Error`, `Sqlite`, `Busy`, `Misuse`, `Open`, and `OpenWalPool`, plus error-inspection helpers (`ErrorCode`, `IsBusy`, `IsMisuse`, `IsOutOfMemory`, `IsCanceled`). See [`doc/std/sqlite.md`](../../doc/std/sqlite.md) for the full API reference.
