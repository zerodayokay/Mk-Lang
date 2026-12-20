# sql

Typed row decoding, ordered migration verification and database fixtures.

Use `mk install --kit sql`, then `import sql`. The Kit is pure Mk. It has
no database dependency. Install the driver you use separately. Both Kits
can travel with the application via [mk vendor](../../doc/kits.md#portable-offline-builds-with-mk-vendor).

## Decode a result

Declare the expected projection once. The query must return exactly
these labels in this order. Use aliases in the SELECT list when a column
has a different name. A missing column fails even for an optional field.

```mk
import sql

struct Invoice {
    export id: str
    export cents: i64
    export memo: ?str
}

gen sql.Row(Invoice)

test "SQL read an invoice" (sys: &System) {
    names := ["id", "cents", "memo"]
    data := [sql.Cell.Text(v: "a"), sql.Cell.Int(v: 1250), sql.Cell.Null]
    row := sql.Record(columns: &names, cells: &data)
    invoice := try Invoice.Decode(row)
    saved := try invoice.CopyRow(sys.arena)
    Assert(saved.id == "a" && saved.cents == 1250 && saved.memo.IsNone())
}
```

`gen sql.Row(T)` accepts a nonempty struct with exported `int`, `i64`,
`bool`, `f64`, `str` and `[]u8` fields or their optionals. The generated
methods have the same visibility as T. The [example](../../tests/programs/kit_sql/tests_invoice.mk)
uses these operations.

| Operation | Result and lifetime |
|---|---|
| `T.Decode(row)` | `sql.Mismatch!T`, checked `noalloc`. Text and bytes borrow the input record. Keep its backing storage alive and unchanged. |
| `T.DecodeCopy(a, row)` | `sql.ReadError!T`. Validate the entire projection first, then copy text and bytes into `a`. |
| `value.CopyRow(a)` | `OutOfMemory!T`. Copy a previously decoded or constructed value. Scalar fields are copied directly. |

The decoder takes time proportional to columns and label bytes. Copies
add the total size of the copied values. Failure returns no partial
object. Earlier allocations in the destination arena stay there on
`OutOfMemory`. Reset a dedicated arena to reclaim them. Inputs remain
available for retry. `sql.CopyBytes(a, bytes)` uses the same ownership
rule for a single byte slice.

`sql.Record(columns, cells)` borrows parallel slices. Use `sql.Cell.Null`
or `Bool`, `Int` (i64), `Float` (f64), `Text` and `Bytes` with a named
`v` payload. A null maps to `none` only for an optional. The decoder
preserves an empty string, an empty blob, false and zero.

`sql.CheckWidth(width, columns, cells)` checks both counts in constant
time. `row.Check(names)` also checks the exact labels. Both avoid
allocation. A `sql.Mismatch(problem, column)` gives the zero-based first
missing or excess slot for `Width`, or the offending position for
`Name`, `Null`, `Type` or `Value`. `problem.Message()` explains the
failure without retaining or formatting data. `sql.ReadError` includes
both `Mismatch` and `OutOfMemory`.

## Use a driver directly

Add the relevant generator to the module with your struct. The caller
supplies the imported types, so local import aliases also work. Keep
`gen sql.Row(Invoice)` if you want to retain values with `CopyRow`.
Each driver generator is independently usable.

| Generator | Read one row |
|---|---|
| `gen sql.SQLiteRow(Invoice, sqlite.Stmt, sqlite.ColumnValue)` | `try Invoice.FromSQLite(&stmt, cols)` with the current `StepRow` or `ReadRow` result. Both the bundled Kit and `std.db.sqlite` expose these types. |
| `gen sql.PgRow(Invoice, pg.Row, pg.Error)` | `try Invoice.FromPg(a, row)` with a [PostgreSQL](../pg/README.md) row. |
| `gen sql.MssqlRow(Invoice, mssql.Row, mssql.Error)` | `try Invoice.FromMssql(row)` with a [SQL Server](../mssql/README.md) row. |

All three check width and exact labels before looking up nullable values.
SQLite checks dynamic storage classes. `sql.SQLiteBool(v, column)` accepts
the integers 0 and 1 only. SQLite looks up each label on the active
statement once. It returns `Mismatch` on an incompatible cell. The
result borrows the copied cells, so subsequent steps are independent as
long as the cells' arena stays valid.

PostgreSQL checks the server type with `ColDesc.Scalar()`, including for
nulls, then calls the driver's getter. SQL Server checks non-null values
through its getters. Both can report a projection mismatch or the
driver's own error. Results borrow the driver row for strings and bytes.
PostgreSQL text-format bytea can additionally borrow the supplied arena.
The work is linear in columns, names and decoded data. Only conversions
that allocate in the driver require more storage. Use the driver's exact
numeric, date and protocol-specific operations for other types.

## Verify a migration history

A `sql.Migration(version, name, statements)` borrows a nonblank name and
one or more complete SQL statements. Versions are positive i64 values
in strictly increasing order. Gaps are allowed. NULs and blank statements
are rejected. Keep migrations immutable once shipped.

1. Acquire the driver's migration lock or open a serializing transaction.
   Read the stored history in version order. An unsuccessful query must
   stop the migration.
2. `try sql.Pending(plan, applied)` verifies the entire plan and
   compares the recorded stamps to a prefix. The returned slice borrows
   only the plan. An empty suffix means the database is current.
3. To stream history, use `var h := try sql.History.Start(plan)`, call
   `try h.Accept(stamp)` for each row and use `h.Remaining()` after a
   successful end of rows. A failed check leaves the index unchanged.
   The verifier retains no stamp or row.
4. For each remaining change run its statements in order and store
   `change.Stamp()` with bound parameters in the same transaction.
   Commit after success and roll back failures. Check the database's
   DDL transaction rules. The Kit never splits SQL, executes statements
   or decides when to commit.

A `Stamp` holds the version, borrowed name and a 32-byte digest.
`Migration.Stamp()` hashes the exact statement bytes in order with
`std.hash` SHA-256, prefixing each with its unsigned 64-bit big-endian
byte length. Formatting changes count as edits. Version and name are
checked separately. The digest is for detecting changes to known
migrations. It does not establish who wrote them or inspect the current
database schema.

`Conflict(reason, index)` gives the first zero-based discrepancy.
`Drift` distinguishes `PlanOrder`, `EmptyName`, `EmptyChange`,
`InvalidStatement`, `Extra`, `Version`, `Name` and `Digest`.
Validation and hashing take linear time in statements and bytes and
use constant auxiliary space. Reading the suffix costs O(1).

### Apply migrations on SQLite

Use `gen sql.SQLiteMigrations(sqlite.Db, sqlite.Error)` in a module that
imports [SQLite](../sqlite/README.md). This emits the following function
in that module. Both the bundled Kit and an application's
`import sqlite = std.db.sqlite` work.

```mk
export MigrateSQLite(
    a: &Arena, io: Io, db: &sqlite.Db, plan: []sql.Migration,
): sql.MigrationError | sqlite.Error!int
```

Pass an exclusively held writer in autocommit mode and a trusted plan.
Reserve `main.mk_migrations` for the version, name and digest. A single
immediate transaction checks installed stamps, applies the remaining
statements with `PrepareStrict`, binds each new stamp and checks the
resulting history again before committing changes. Each string must be
one complete statement. Use the driver's other operations for transaction
control and connection settings. The return value counts applied changes.

History is read in version order using one row arena. The maximum copied
name plus digest per stored row is 4,128 bytes. Verification and hashing
are linear in the plan and stamps, in addition to database work. Result
rows from migration statements are stepped through and discarded. The
adapter releases scratch storage on every exit.

- `InTransaction` leaves a caller's existing transaction untouched.
- `InvalidStamp(index)` reports an oversized name (over 4,096 bytes),
  a stored row with invalid storage or length, or a missing stamp after
  insertion.
- `Conflict` reports drift as above. SQLite errors, including cancellation
  and storage failures, retain their driver error types.
- Failure after beginning triggers a rollback with cancellation masked.
  `RollbackFailed` means the connection is still in a transaction. Stop
  using that connection or pool. Reopen and verify history after a commit
  failure to determine whether a change became durable.

The [register example](../../tests/programs/sqlite_offline) upgrades an
existing table to include FTS5, tests a suppressed history write, cancels
reads and checks both the table and index after simulated power loss.

## Fixtures and checks

`try sql.Fixture.New(columns, cells)` borrows row-major values. It rejects
zero width and incomplete rows with `InvalidFixture(width, cells)`.
Construction, `Len()` and `At(i)` cost O(1). `At` returns `none` outside
the row range. `try expected.Compare(actual)` compares labels, types and
payloads in order without allocation in O(columns + bytes). Two nulls
match. Floats use Mk equality, so NaN differs even from itself.

From the checkout with the Kits available, run

```sh
mk test --strict -j 2 --run SQL kits/sql
mk test --strict -j 2 --run SQL tests/programs/kit_sql
mk test --strict -j 2 --run "SQL adapters" tests/programs/sql_drivers
```

The [driver fixtures](../../tests/programs/sql_drivers) also exercise
transaction rollback, reapplication and duplicate suppression on temporary
tables. Set `MK_SQL_PG_URL` for a test PostgreSQL connection or
`MK_SQL_EXPRESS=1` for local Windows SQL Server Express. Use
`--show-output --run "SQL live PostgreSQL"` or
`--show-output --run "SQL live SQL Server"` on the last package.
A live check without its setting returns early. Only the printed
verification line indicates that it exercised the server.
