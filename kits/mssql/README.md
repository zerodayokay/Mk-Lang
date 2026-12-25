# mssql

Native Microsoft SQL Server TDS 7.4 / 8.0 client kit for Mk (`x86_64-windows`, `x86_64-linux`, `aarch64-linux`, `aarch64-macos`). Implements the complete MS-TDS wire protocol in pure safe Mk with zero static C link dependencies:

- **TCP + TDS 7.4 TLS (`Optional`, `Require`, `Disable`) + TDS 8.0 (`Strict`)**: full-session TDS-encapsulated TLS (`TdsBridgeTransport`), `ENCRYPT_OFF` login-only TLS with zero-`unsafe` TCP stream reclaim to plaintext, and TDS 8.0 direct TLS-first (`alpn: ["tds/8.0"]`, `TDSVersion = 0x08000000`).
- **Windows Named Pipes + Windows Integrated Auth (SSPI)**: overlapped Win32 Named Pipes (such as local SQL Server Express `\\.\pipe\MSSQL$SQLEXPRESS\sql\query`) and SSPI Negotiate/NTLM/Kerberos (current logon or explicit `WindowsCreds`), loaded dynamically at runtime via `std.dl` (`kernel32.dll` / `secur32.dll`) exclusively in `src/plat/windows/plat.mk`. All other modules contain zero `unsafe`.
- **SQL-injection-proof parameterized queries**: `Exec`, `Query`, `QueryOne`, `QueryOpt`, and `QueryMulti` automatically dispatch parameterized calls through TDS `RPC_REQUEST (0x03)` `sp_executesql` (`ProcID = 10`) with typed `@p1 .. @pN` parameters and automatic PLP streaming above 8,000 bytes.
- **Full SQL Server type coverage**: `BIT`, `TINYINT`/`SMALLINT`/`INT`/`BIGINT`, `REAL`/`FLOAT`, lossless 128-bit `DECIMAL`/`NUMERIC`, `MONEY`/`SMALLMONEY`, `NVARCHAR`/`NCHAR` (UTF-16LE), `VARCHAR`/`CHAR` (UTF-8 / CP1252), `VARBINARY`/`BINARY`, `NVARCHAR(MAX)`/`VARCHAR(MAX)`/`VARBINARY(MAX)` (PLP), mixed-endian `UNIQUEIDENTIFIER` (`Data1`/`Data2`/`Data3` LE <-> RFC 4122 BE), `DATE`, `TIME`, `DATETIME`, `DATETIME2`, `DATETIMEOFFSET` (UTC wire conversion), and `NBCROW (0xD2)` null-bitmap decoding.
- **Stored procedures, native transactions, pooling, and cancellation**: `CallProc` (`RETURNSTATUS` + `RETURNVALUE` output parameters + rows), linear `Tx` (`TRANS_MGR_REQ 0x0E` + `ALL_HEADERS` `TransactionDescriptor` + `Savepoint` / `RollbackTo` / `WithTx`), concurrent `Pool` using the TDS `RESETCONNECTION (0x08)` header bit for zero-extra-round-trip reuse, and cooperative `ATTENTION (0x06)` cancellation.

## Install

Add `mssql` from the toolchain's `kits/` directory:

```sh
mk install --kit mssql
```

Or declare it in `pkg.mk`:

```mk
const Package = pkg.Package(
    name: "app",
    mk: "0.16",
    bins: [pkg.Bin(name: "app", root: "src", subsystem: "console")],
    deps: [pkg.Dep(name: "mssql", kit: "mssql")],
)
```

Then `import mssql` in your modules. See the [kits guide](../../doc/kits.md) for `MK_KITS`, local `replace` overrides, and `mk vendor` offline builds.

## Quick start

### Local Windows SQL Server Express (Named Pipe + Windows Integrated Auth)

```mk
import mssql

QueryLocalExpress(h: &Heap, a: &Arena, io: Io): mssql.Error!str from a {
    cfg := mssql.LocalExpressConfig("master")
    var conn := try mssql.Connect(h, a, io, &cfg)
    defer conn.Close(io)

    params: [1]mssql.Param = [mssql.Param.I32(v: 42)]
    row := try conn.QueryOne(a, io, "SELECT @@VERSION AS ver, @p1 AS answer", &params)
    return try row.Str(0)
}
```

### TCP + SQL Auth + TLS (`sqlserver://` URL)

```mk
import mssql

QueryTcpTls(h: &Heap, a: &Arena, io: Io): mssql.Error!i64 {
    url := "sqlserver://sa:StrongPass!@127.0.0.1:1433/master?encrypt=require&trustServerCertificate=true"
    var conn := try mssql.ConnectUrl(h, a, io, url)
    defer conn.Close(io)

    row := try conn.QueryOne(
        a,
        io,
        "SELECT CAST(COUNT(*) AS BIGINT) FROM sys.databases",
        &mssql.NoParams,
    )
    return try row.I64(0)
}
```

### Encryption modes

| `EncryptMode` | Wire behavior | Typical use |
|---|---|---|
| `Optional` (default on TCP) | TDS 7.4 `ENCRYPT_OFF`: TLS encrypts `LOGIN7`, then reclaims the raw TCP stream to plaintext for `LOGINACK` and queries (or keeps TLS if server demands `ENCRYPT_REQ`) | Default SQL Server instances with optional encryption |
| `Require` | TDS 7.4 `ENCRYPT_ON`: full-session TLS tunneled through TDS `0x12 PRELOGIN` during handshake, then raw TLS records | Encrypted TCP production connections |
| `Strict` | TDS 8.0: direct TLS-first handshake (`alpn: ["tds/8.0"]`, `LOGIN7` `TDSVersion = 0x08000000`) before `PRELOGIN` | SQL Server 2022+ with configured TLS certificate |
| `Disable` (default on `WinPipe`) | TDS 7.4 `ENCRYPT_NOT_SUP`: plaintext session (fails `TlsRequired` if server demands encryption) | Local Windows Named Pipes (`.\SQLEXPRESS`) |

Supply a custom CA bundle via `cfg.ca_pem` (PEM text) or set `cfg.trust_server_certificate = true` for self-signed development servers.

### Parameterized queries and SQL types

Positional parameters map to `@p1`, `@p2`, ... in `sp_executesql`:

```mk
params: [5]mssql.Param = [
    mssql.Param.I32(v: 101),
    mssql.Param.Str(v: "Café 🚀"),
    mssql.Param.Decimal(v: "-12345678901234.5678"),
    mssql.Param.Uuid(v: try mssql.ParseUuid("6f9619ff-8b86-d011-b42d-00c04fc964ff")),
    mssql.Param.DateTimeOffset(v: mssql.SqlDateTimeOffset(
        year: 2026, month: 6, day: 15, hour: 23, minute: 30, second: 0,
        nanos: 123_456_700, scale: 7, offset_minutes: 240,
    )),
]
_ = try conn.Exec(a, io, "INSERT INTO items VALUES (@p1, @p2, @p3, @p4, @p5)", &params)
```

| SQL Server type | `Param` variant | `Row` getters |
|---|---|---|
| `NULL` | `Param.Null` / `Param.NullBytes` | `IsNull(col)`, `*Opt(col)` |
| `BIT` | `Param.Bool(bool)` | `Bool`, `BoolOpt` |
| `TINYINT` / `SMALLINT` / `INT` / `BIGINT` | `Param.I16`, `I32`, `I64`, `Int` | `I16`, `I16Opt`, `I32`, `I64`, `Int`, `*Opt` |
| `REAL` / `FLOAT` | `Param.F32`, `F64` | `F32`, `F32Opt`, `F64`, `F64Opt` |
| `DECIMAL` / `NUMERIC` / `MONEY` / `SMALLMONEY` | `Param.Decimal(str)` | `Decimal`, `DecimalOpt` (lossless base-10) |
| `NVARCHAR` / `NCHAR` / `VARCHAR` / `CHAR` / `NVARCHAR(MAX)` | `Param.Str(str)` | `Str`, `StrOpt` (auto-PLP > 8,000 B) |
| `VARBINARY` / `BINARY` / `VARBINARY(MAX)` | `Param.Bytes([]u8)` | `Bytes`, `BytesOpt` (auto-PLP > 8,000 B) |
| `UNIQUEIDENTIFIER` | `Param.Uuid([16]u8)` | `Uuid`, `UuidStr`, `UuidOpt` (RFC 4122) |
| `DATE` | `Param.Date(SqlDate)` | `Date`, `DateOpt` |
| `TIME` | — | `Time`, `TimeOpt` |
| `DATETIME` / `DATETIME2` | `Param.DateTime2(SqlDateTime2)` | `DateTime2`, `DateTime2Opt` |
| `DATETIMEOFFSET` | `Param.DateTimeOffset(SqlDateTimeOffset)` | `DateTimeOffset`, `DateTimeOffsetOpt` |

### Row counts and large values

A result set reports its own affected row count, or zero when SQL Server omits the count. The total includes counted statements that return no columns. The driver reports `Protocol` for a count or sum outside the signed 64-bit range, a row without a descriptor, or a declared [large-value length](https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-tds/3f983fde-0509-485a-8c40-a9fa6679a828) that disagrees with the chunks. A known length permits one allocation for the payload. An unknown length grows with the received chunks. Both forms require a terminator. An empty value and SQL `NULL` remain distinct.

### Calendar dates and timestamps

The date codecs use [`time.CivilDate`](../../doc/std/time.md#calendar-days) internally. The public `SqlDate` and timestamp fields keep their SQL Server ranges. Calendar conversion takes constant time and allocates nothing. Writing the resulting bytes can still grow the caller's buffer.

- [`DATE`](https://learn.microsoft.com/en-us/sql/t-sql/data-types/date-transact-sql), `DATETIME2` and `DATETIMEOFFSET` use a three-byte count from 0001-01-01 through 9999-12-31. Invalid dates and out-of-range wire counts fail with `Protocol`.
- [`DATETIMEOFFSET`](https://learn.microsoft.com/en-us/sql/t-sql/data-types/datetimeoffset-transact-sql) carries UTC on the wire and exposes local fields plus a signed offset in minutes. The adapter checks the date on both sides of the shift. An offset outside −840 through +840 minutes, invalid local clock fields or a shift past either year boundary fails with `Protocol`.
- [TDS time fields](https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-tds/786f5b8a-f87d-4980-9070-b9b7274c681d) in `TIME`, `DATETIME2` and `DATETIMEOFFSET` take three bytes at scales 0–2, four at 3–4 and five at 5–7. A non-null value must have the matching width and represent a time before midnight at the end of the day. A malformed response returns `Protocol` and marks the connection broken.
- [`DATETIME`](https://learn.microsoft.com/en-us/sql/t-sql/data-types/datetime-transact-sql) counts signed days from 1900-01-01 and accepts dates from 1753-01-01 through 9999-12-31. `SMALLDATETIME` uses the same epoch with an unsigned 16-bit day count. The driver checks that the time is below 25,920,000 ticks of 1/300 second for `DATETIME` or 1,440 whole minutes for `SMALLDATETIME`, including nullable columns. A non-null [nullable legacy timestamp](https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-tds/ce3183a6-9d89-47e8-a02f-de5a1a1303de) must match its declared width of four or eight bytes.

For outgoing timestamps, hours run from 0 through 23, minutes and seconds from 0 through 59, and nanoseconds from 0 through 999,999,999. Invalid fields return `Protocol` before the request goes on the wire. Correct the parameter and retry on the same connection. The writer caps the scale at seven and drops fractional digits beyond the selected precision.

### UUID parameters and nullable columns

`ParseUuid` requires the `8-4-4-4-12` hyphenated layout with hex digits in either case. It returns 16 network-order bytes without allocation, or `Protocol` on malformed input. `FormatUuid` writes the lowercase grouped spelling into the caller's arena or returns `OutOfMemory`.

Use [`uuid.Uuid`](../../doc/std/uuid.md) directly with the parameter and row APIs. They take and return the bytes in network order. The driver applies `SwapUuidEndian` to the first three fields at the TDS boundary. For an existing column, `UuidOpt` and `UuidStrOpt` return `none` for SQL `NULL` and preserve an all-zero UUID as a value. Both getters return `TypeMismatch` for a negative index or an index at or beyond `row.Len()`. A separate `IsNull` check returns true for an out-of-range index.

```mk
import mssql
import std.uuid

Manager(a: &Arena, io: Io, conn: mut mssql.Conn, employee: uuid.Uuid): mssql.Error!?uuid.Uuid {
    params := [mssql.Param.Uuid(v: employee.Bytes())]
    row := try conn.QueryOne(a, io, "SELECT manager_id FROM employees WHERE id = @p1", &params)
    bytes := try row.UuidOpt(0) else return none
    return some(uuid.FromBytes(bytes))
}
```

### Transactions and savepoints

`Tx` is a `linear` handle that propagates SQL Server's `TransactionDescriptor` in `ALL_HEADERS` on every statement:

```mk
var tx := try conn.Begin(a, io)
onerr tx.RollbackOrIgnore(a, io)

_ = try tx.Exec(a, io, "INSERT INTO accounts VALUES (@p1)", &p1)
try tx.Savepoint(a, io, "sp_step2")
_ = try tx.Exec(a, io, "INSERT INTO accounts VALUES (@p1)", &p2)
try tx.RollbackTo(a, io, "sp_step2")
try tx.Commit(a, io)
```

Or use `mssql.WithTx` / `mssql.WithTxOpts` for automatic commit-on-success / rollback-on-error scoping.

### Stored procedures (`CallProc`)

```mk
p: [2]mssql.NamedParam = [
    mssql.NamedParam(name: "@in_val", value: mssql.Param.I32(v: 15), output: false),
    mssql.NamedParam(name: "@out_val", value: mssql.Param.I32(v: 0), output: true),
]
res := try conn.CallProc(a, io, "#my_proc", &p)
// res.return_status (?i32), res.output_params ([]ReturnParam), res.rows (Rows)
```

### Read one result at a time

Use `Conn.Stream` or `Tx.Stream` for reports, and `Conn.StreamProc` for a stored procedure. `Query`, `QueryMulti` and `CallProc` still keep all rows. Small queries often need less storage that way.

```mk
import mssql

export Report(c: mut mssql.Conn, meta: &Arena, scratch: mut Arena, io: Io): mssql.Error!int {
    var stream := try c.Stream(
        meta,
        io,
        "SELECT id FROM invoice ORDER BY id",
        &mssql.NoParams,
        65536,
    )
    defer stream.Close()
    var count := 0
    for {
        item := try stream.Next(&scratch, io) else break
        match item {
            .Data(row) {
                if try row.I32(0) > 0 {
                    count += 1
                }
            }
            _ {}
        }
        scratch.Reset()
    }
    return count
}
```

Use separate arenas for the stream and for events. The stream borrows the connection exclusively and keeps a read window of at most 2 KiB, a reusable token buffer and the current schema. The last argument bounds each token in wire bytes, including the tag, metadata or row, lengths and chunk headers. The existing message, packet and column limits also apply. The byte limit applies before decoding. Plan space for decoded columns, names, converted text, variable-length values and arena growth too. A large binary value goes straight into the row arena in chunks. Text conversion can require both the source bytes and the decoded text.

`Next` returns an event owned by its arena. Call `row.Copy(keep)` before resetting that arena to save a row, including its names, decimal text, strings and binary fields. Each `Begin` and `End` pair delimits one result, even with zero `Data` events. A counted statement without columns emits `Count`. Procedures may send `Status` and `Output` after the last row. Read through `none` for all events, including `Info`, and for the final `RowsAffected()` total. A later statement can still fail after earlier rows were delivered.

Call `Finish(io)` to discard remaining events and check for late errors before reusing the connection. Both iteration and finishing take time linear in the data read. Always call `Close()` to release the loan. It does no I/O. A connection closed out of an incomplete response stays broken and the pool drops it. An invalid nonpositive token budget fails before sending the request. A token beyond the limit, a truncated packet or an allocation failure during the response ends iteration. Close the stream and replace the connection.

### Connection pooling

`Pool` bounds concurrent connections with `sync.Semaphore` (supporting blocking `Acquire` and non-blocking `TryAcquire`, plus `Io`-free `Discard()`), tracks idle/active metrics via `Stats`, and stamps the TDS `RESETCONNECTION (0x08)` bit onto the next request of a reused connection (zero extra network round-trip):

```mk
var pcfg := mssql.DefaultPoolConfig(cfg)
pcfg.max_conns = 16
var pool := try mssql.OpenPool(h, a, io, &pcfg)
defer pool.Close(io)

var pc := try pool.Acquire(a, io)
defer pc.Release(io)
row := try pc.Conn().QueryOne(a, io, "SELECT 1", &mssql.NoParams)
```

### Error classification and cancellation

- `ErrorNumber(&e)` extracts the SQL Server error number from `ServerError`.
- `IsUniqueViolation(&e)` (`2627` / `2601`), `IsForeignKeyViolation(&e)` (`547`), `IsDeadlock(&e)` (`1205`), and `IsTransient(&e)` classify common failures.
- Cancellation before reading any response bytes can send TDS `ATTENTION`. A successful drain through `DONE_ATTN` returns `CanceledByAttn` and permits reuse. A stream limits each message in this recovery path to the smaller of its token budget and the connection message limit. Cancellation after a partial read leaves the connection broken. Check `IsHealthy()` after closing the stream.

## Running tests

The separate `LIVE bounded` test uses Windows SQL Server Express or `MK_MSSQL_URL`. Set `MK_MSSQL_LIVE=1` for the local instance and run `mk test --show-output --run "LIVE bounded" kits/mssql`. A successful connection prints the row count, output value and reuse result. A run without the service enabled does not check live compatibility.

### Offline suite (codecs + deterministic `std.sim` TDS 7.4 server)

```sh
mk test kits/mssql
```

Cross-target compilation check:

```sh
mk check --target=x86_64-linux kits/mssql
mk check --target=aarch64-linux kits/mssql
mk check --target=aarch64-macos kits/mssql
```

### Live integration & benchmark suite

Set `MK_MSSQL_LIVE=1` to run the full end-to-end integration and throughput benchmark suite against:

1. Local Windows SQL Server Express (`\\.\pipe\MSSQL$SQLEXPRESS\sql\query`, override with `MK_MSSQL_URL`)
2. TCP SQL Server with SQL Auth + TDS TLS (`127.0.0.1:14330`, override with `MK_MSSQL_TCP_URL`)

```powershell
$env:MK_MSSQL_LIVE = "1"
mk test --show-output kits/mssql
```
