# Offline expense register

Use the [setup, commands and expected output](../../../kits/sqlite/README.md#upgrade-and-search-a-local-register)
with a fresh database file. This example stores signed integer cents and
indexes append-only memos. It accepts a reference of 1 to 64 bytes, a memo
of up to 4,096 bytes and an FTS5 query of up to 4,096 bytes.

The [schema and report](register.mk) use the same operations with both
SQLite builds. The application selects the Kit in [pkg.mk](pkg.mk).
For an application-supplied amalgamation, declare the C source and
`sqlite3` import described in the [SQLite guide](../../../doc/std/sqlite.md),
enable FTS5, remove the SQLite Kit dependency, retain `sql` and use
`import sqlite = std.db.sqlite`. Only one build should provide SQLite.

From the checkout run

```sh
mk test --strict -j 2 --run "SQLite offline" tests/programs/sqlite_offline
go test -p 2 -run '^(TestSqliteOfflineRegister|TestSqliteReaderLoans)$' ./std
```

The Go tests build the same application through both paths in temporary
directories. With `MK_EVIDENCE` set, the application-supplied build reads
`vendor/sqlite/sqlite3.c` and `vendor/sqlite/sqlite3.h` under it. Otherwise
the test supplies a copy of the checkout's amalgamation explicitly. No
network or external database server is required.
