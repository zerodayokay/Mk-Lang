# pg

Pure-Mk, zero-C, zero-`unsafe` PostgreSQL v3.0 client kit. Implements native TLS 1.2/1.3 upgrade (`SSLRequest`), RFC 7677 SCRAM-SHA-256 authentication with SASLprep and constant-time server verification, legacy MD5 auth, Extended Query Protocol with a bounded per-connection LRU prepared statement cache, full binary and text codecs, pipelining, linear transactions with savepoints, `COPY IN` / `COPY OUT` streaming, `LISTEN` / `NOTIFY`, out-of-band `CancelRequest`, and a lock-free slot-based concurrent connection pool.

## Install

Add `pg` offline from the toolchain's `kits/` directory:

```sh
mk install --kit pg
```

Or declare it in `pkg.mk`:

```mk
const Package = pkg.Package(
    name: "api",
    mk: "0.16",
    bins: [pkg.Bin(name: "api", root: "src", subsystem: "console")],
    deps: [pkg.Dep(name: "pg", kit: "pg")],
)
```

Then `import pg` in any module of your package. Because `kits/pg` has zero `c_sources`, zero `c_imports`, and zero `unsafe_modules`, consumer packages need no `unsafe_deps` grant. See the [kits guide](../../doc/kits.md) for `MK_KITS`, local `replace` overrides, and `mk vendor` offline builds.

## Quick start

### Connect & parameterized queries

```mk
import pg

export Main(sys: &System): pg.Error|WriteError!void {
    var arena := try Arena.New(sys.heap)
    defer arena.Free()

    // Connect via URI or structured Config with partial zero initialization
    var conn := try pg.ConnectUrl(
        sys.heap,
        &arena,
        sys.io,
        "postgres://postgres:secret@127.0.0.1:5432/mydb?sslmode=prefer",
    )
    defer conn.Close(sys.io)

    _ = try conn.ExecSimple(
        &arena,
        sys.io,
        "CREATE TEMP TABLE users (id int4 PRIMARY KEY, name text NOT NULL)",
    )

    var ins: [2]pg.Param = [pg.Param.I32(v: 1), pg.Param.Str(v: "Ada Lovelace")]
    _ = try conn.Exec(&arena, sys.io, "INSERT INTO users (id, name) VALUES ($1, $2)", &ins)

    // Repeated queries reuse the LRU prepared statement cache and decode in binary format
    var q: [1]pg.Param = [pg.Param.I32(v: 1)]
    row := try conn.QueryOne(&arena, sys.io, "SELECT id, name FROM users WHERE id = $1", &q)
    id := try row.I32(0)
    name := try row.Str(1)
    try sys.Print("user #{id}: {name}\n")
}
```

### TLS & SCRAM-SHA-256

`Config` supports partial zero initialization (`..zero`), defaulting `port` to `5432`, `ssl_mode` to `SslMode.Prefer`, `connect_timeout` to `10s`, and `limits` to `DefaultLimits()`:

```mk
cfg := pg.Config(
    host: "db.example.com",
    user: "app",
    password: "secret",
    database: "prod",
    ssl_mode: pg.SslMode.VerifyFull,
    ca_pem: some(root_ca_pem),
    ..zero
)
var conn := try pg.Connect(sys.heap, &arena, sys.io, &cfg)
defer conn.Close(sys.io)
```

| `SslMode` | Behavior |
|---|---|
| `Prefer` (default) | Sends `SSLRequest`; upgrades to TLS 1.2/1.3 on `'S'`, falls back to plaintext on `'N'` |
| `Disable` | Plaintext TCP or Unix domain socket without `SSLRequest` |
| `Require` | Requires TLS (`SslRequired` on `'N'`); skips certificate chain and hostname checks |
| `VerifyCa` | Requires TLS and verifies the certificate chain against `ca_pem` or system roots (skips hostname check) |
| `VerifyFull` | Requires TLS and verifies both the certificate chain and server hostname |

Authentication automatically negotiates **SCRAM-SHA-256** (RFC 5802 / RFC 7677 with SASLprep normalization, 18-byte CSPRNG nonce, PBKDF2 iteration bounds `Limits.min_scram_iters..Limits.max_scram_iters`, constant-time `crypto.Equal` server signature check, and `crypto.Wipe` of derived keys), **MD5** (`md5` + hex), **Cleartext**, or **Trust**.

### Parameter types & binary/text decoders

Every `Row` getter decodes both PostgreSQL binary wire format (requested automatically on cached and explicitly prepared statements) and text wire format, with nullable `*Opt` counterparts returning `?T`:

| PostgreSQL Type | OID | `Param` Variant | `Row` Getter |
|---|---|---|---|
| `NULL` | `0` | `Param.Null` | `IsNull(col)` / `*Opt(col)` |
| `bool` | `16` | `Param.Bool(v)` | `Bool(col)` / `BoolOpt(col)` |
| `int2` | `21` | `Param.I16(v)` | `I16(col)` / `I16Opt(col)` |
| `int4` | `23` | `Param.I32(v)` | `I32(col)` / `I32Opt(col)` |
| `int8` | `20` | `Param.I64(v)`, `Param.Int(v)` | `I64(col)`, `Int(col)` |
| `float4` / `float8` | `700` / `701` | `Param.F32(v)`, `Param.F64(v)` | `F32(col)`, `F64(col)` |
| `text` / `varchar` | `25` / `1043` | `Param.Str(v)` | `Str(col)` (zero-copy) |
| `bytea` | `17` | `Param.Bytes(v)` | `Bytes(a, col)` (binary zero-copy or `\x` hex) |
| `uuid` | `2950` | `Param.Uuid([16]u8)` | `Uuid(col)`, `UuidStr(a, col)` |
| `json` / `jsonb` | `114` / `3802` | `Param.Json(v)`, `Param.Jsonb(v)` | `Str(col)` (strips JSONB v1 header) |
| `date` | `1082` | `Param.Date(days)` | `Date(col)` (days since 2000-01-01) |
| `timestamp` / `timestamptz` | `1114` / `1184` | `Param.TimestampUs(us)`, `Param.TimestamptzUs(us)`, `Param.Time(t)` | `TimestampUs(col)`, `Time(col)` (`std.time.Time`) |
| `numeric` | `1700` | `Param.Numeric(text)` | `Numeric(a, col)` (exact base-10000 binary or text) |
| `int4[]` / `int8[]` / `text[]` | `1007` / `1016` / `1009` | `Param.I32Array`, `Param.I64Array`, `Param.StrArray` | `I32Array(a, col)`, `I64Array(a, col)`, `StrArray(a, col)` |

### UUID parameters and nullable columns

`ParseUuid` reads 32 hexadecimal digits in either case, compact or grouped as `8-4-4-4-12`. Both forms accept a surrounding pair of braces. It returns 16 bytes by value without allocating. A missing digit or misplaced hyphen returns `Protocol`. The `Row.Uuid` getter reports malformed text as `TypeMismatch` for that column. `FormatUuid` writes the lowercase grouped spelling into the caller's arena or returns `OutOfMemory`.

To keep an ID beyond the query arena's lifetime, copy its 16 network-order bytes into a [`uuid.Uuid`](../../doc/std/uuid.md). For an existing column, `UuidOpt` and `UuidStrOpt` return `none` for SQL `NULL` and preserve an all-zero UUID as a value. They also return `none` for a negative index or an index at or beyond `row.Len()`, matching `IsNull`. Check the index first when a missing column should be an error. The required getter `Uuid` returns `TypeMismatch` for either a null or a missing column.

```mk
import pg
import std.uuid

Manager(a: &Arena, io: Io, conn: mut pg.Conn, employee: uuid.Uuid): pg.Error!?uuid.Uuid {
    params := [pg.Param.Uuid(v: employee.Bytes())]
    row := try conn.QueryOne(a, io, "SELECT manager_id FROM employees WHERE id = $1", &params)
    bytes := try row.UuidOpt(0) else return none
    return some(uuid.FromBytes(bytes))
}
```

### Bounded reports

`Query` retains the whole result. `QueryOne` and `QueryOpt` keep at most one row in the query arena. They still read the rest so a late server error takes precedence over a cardinality error. A synchronized connection can run the next query after `NoRows` or `TooManyRows`.

Use `Conn.Stream` or `Tx.Stream` to process a large result in wire order. Give the descriptors and the current batch separate arenas. This example counts positive invoice amounts. It resets the scratch arena after each batch. Give it an arena with no other live values.

```mk
import pg

export Report(c: mut pg.Conn, meta: &Arena, scratch: mut Arena, io: Io): pg.BatchError!int {
    var stream := try c.Stream(meta, io, "SELECT amount FROM invoice ORDER BY id", &pg.NoParams)
    onerr stream.Abandon()
    var count := 0
    for {
        batch := try stream.NextBatch(&scratch, io, 64, 65536)
        if batch.Len() == 0 { break }
        for i in 0..batch.Len() {
            amount := try batch.Row(i).Decimal(&scratch, 0)
            if amount.Coefficient() > 0 {
                count += 1
            }
        }
        scratch.Reset()
    }
    try stream.Close(io)
    return count
}
```

- `Stream` sends one extended query and reads through BindComplete. It borrows the connection exclusively. `Cols()` lends the descriptors in the query arena. Use a fresh query arena or reset it between reports.
- `Next(a, io)` copies one row into `a` and returns `none` at the end. `NextBatch(a, io, rows, bytes)` returns a `RowBatch`. Its `Len()`, `Bytes()` and `Row(i)` take constant time. Read indices from zero up to but excluding `Len()`. An empty batch means the server finished. Both methods copy each received row body once. Reset the row arena only after the last use of its rows. `Row.Copy(a)` duplicates names and non-null cell bytes in another arena to keep a row beyond either lifetime.
- `NextBatch` uses the `pg.BatchError` set, which adds two retryable errors to `pg.Error`. Both bounds must be positive. `InvalidBatchLimit` and `BatchTooSmall(need)` leave the next row available. Raise the limit or call `Next`. The byte limit counts DataRow bodies including lengths and null markers. The connection can hold one full message up to `Limits.max_message_bytes`. The row arena also needs space for cell views and arena growth. Reading costs linear time in the bytes and columns. Async notifications and session parameters use connection storage.
- A batch may stop before the end of the result. `Close(io)` checks and drains the rest without copying more rows. A late server error can still occur. When a read or close fails, use `Abandon()` to end the loan. It performs no I/O. Until ReadyForQuery the connection remains tainted and pool release discards it. On an allocation error the row arena may contain a partial batch. Reset it after leaving the stream.
- `Param.CivilDate` and `Row.CivilDate` convert finite dates without using an instant. The getter accepts binary and ISO text, including the BC suffix. Mk year zero is 1 BC. Infinite values stay available through the binary day-count getter. `Param.Decimal(a, amount)` writes an exact NUMERIC parameter into `a`. `Row.Decimal(a, i)` reads its full scale. It returns `TypeMismatch` for special values or decimals that do not fit. Use `Row.Numeric` for the complete spelling. Invalid binary groups give `Protocol`.

The statement cache remembers 16 candidate slots (64 bytes per connection). It checks the full SQL text and parameter OIDs before reusing a slot. A collision falls back to the dense scan. Eviction still uses the least recently used entry. Repeating a small set of queries benefits most. A scan through every cached query can cost an extra probe.

### Transactions & savepoints

`Tx` is a `linear mut view struct` borrowing `mut Conn`. Every code path must end `Tx` with `Commit`, `Rollback`, or `RollbackOrIgnore`:

```mk
Transfer(conn: mut pg.Conn, a: &Arena, io: Io): pg.Error!void {
    var tx := try conn.BeginOpts(a, io, pg.TxOptions(isolation: pg.Isolation.Serializable, ..zero))
    onerr tx.RollbackOrIgnore(io)

    var p1: [1]pg.Param = [pg.Param.I32(v: 100)]
    _ = try tx.Exec(a, io, "UPDATE accounts SET bal = bal - $1 WHERE id = 1", &p1)

    try tx.Savepoint(a, io, "bonus")
    _ = tx.Exec(a, io, "INSERT INTO bonuses (acct) VALUES ($1)", &p1) else {
        try tx.RollbackTo(a, io, "bonus")
        pg.ExecTag(tag: "", rows_affected: 0)
    }
    try tx.ReleaseSavepoint(a, io, "bonus")
    try tx.Commit(a, io)
}
```

### Pipelining

Batch many Extended Queries into a single wire flush and `Sync` round-trip:

```mk
var pipe := conn.Pipeline()
onerr pipe.Discard()
for i in 0..1000 {
    var p: [1]pg.Param = [pg.Param.I32(v: Trunc[i32](i))]
    try pipe.PushQuery(&arena, "SELECT $1::int4 * 2", &p)
}
results := try pipe.Sync(&arena, sys.io)
```

### `COPY IN` / `COPY OUT`

```mk
var cin := try conn.CopyIn(&arena, sys.io, "COPY metrics FROM STDIN WITH (FORMAT csv)")
onerr cin.Abandon()
try cin.WriteChunk(sys.io, b"1,0.42\n2,0.88\n")
tag := try cin.Finish(&arena, sys.io)
```

```mk
var cout := try conn.CopyOut(&arena, sys.io, "COPY metrics TO STDOUT WITH (FORMAT csv)")
onerr cout.Abandon()
for chunk := try cout.NextChunk(&arena, sys.io) {
    _ = chunk
}
try cout.Close(sys.io)
```

### `LISTEN` / `NOTIFY` & out-of-band cancellation

```mk
try conn.Listen(&arena, sys.io, "jobs")
notif := try conn.WaitNotification(&arena, sys.io)
try conn.Unlisten(&arena, sys.io, "jobs")
```

To cancel a long-running query from another task, take a copyable `Send + Share` `CancelToken` before running the query and call `tok.Cancel(sys.heap, io)`:

```mk
tok := conn.CancelToken()
scope s := sys.io.Scope() {
    s.go CancelAfterTimeout(sys.heap, sys.io, tok)
    _ = conn.ExecSimple(&arena, sys.io, "SELECT pg_sleep(10)") else { pg.ExecTag(tag: "", rows_affected: 0) }
}
```

### Concurrent connection pool

`Pool` is `Send + Share`, bounds active connections via `sync.Semaphore`, tracks idle/lifetime/health-check intervals per slot with zero cross-slot lock contention, and automatically discards tainted or mid-transaction connections on `Release`:

```mk
cfg := try pg.ParseUrl(&arena, url)
pcfg := pg.PoolConfig(conn: cfg, max_conns: 16, min_idle: 2, ..zero)
var pool := try pg.NewPool(sys.heap, &arena, sys.io, &pcfg)
defer pool.Close(sys.io)

{
    var pc := try pool.Acquire(&arena, sys.io)
    defer pc.Release(sys.io)
    row := try pc.Conn().QueryOne(&arena, sys.io, "SELECT 1", &pg.NoParams)
    _ = try row.I32(0)
}
```

## Core API

| Category | Exports |
|---|---|
| **Entry points** | `Connect`, `ConnectUrl`, `ConnectTransport`, `ConnectTls`, `NewPool`, `NewPoolUrl`, `ParseUrl` |
| **Config** | `Config`, `DefaultConfig`, `PoolConfig`, `DefaultPoolConfig`, `Limits`, `DefaultLimits`, `SslMode`, `Isolation`, `TxOptions` |
| **Connection** | `Conn` (`Ping`, `ExecSimple`, `Exec`, `Query`, `QueryOne`, `QueryOpt`, `Stream`, `Prepare`, `ExecPrepared`, `QueryPrepared`, `Deallocate`, `Begin`, `BeginOpts`, `Pipeline`, `CopyIn`, `CopyOut`, `Listen`, `Unlisten`, `WaitNotification`, `DrainNotifications`, `CancelToken`, `Cancel`, `ServerParam`, `StmtCacheStats`, `ClearStmtCache`, `Close`, `Abandon`), `PreparedStmt`, `CancelToken` |
| **Transactions** | `Tx` (`Exec`, `ExecSimple`, `Query`, `QueryOne`, `QueryOpt`, `Stream`, `Savepoint`, `RollbackTo`, `ReleaseSavepoint`, `Commit`, `Rollback`, `RollbackOrIgnore`), `WithTx` |
| **Streaming & batch** | `RowStream` (`Cols`, `Next`, `NextBatch`, `Close`, `Abandon`), `RowBatch` (`Len`, `Bytes`, `Row`), `Pipeline` (`PushExec`, `PushQuery`, `Len`, `Sync`, `Discard`), `PipelineResult`, `CopyIn` (`WriteChunk`, `Finish`, `Abort`, `Abandon`), `CopyOut` (`NextChunk`, `Close`, `Abandon`) |
| **Pooling** | `Pool` (`New`, `NewUrl`, `Acquire`, `TryAcquire`, `Stats`, `Close`), `PooledConn` (`Conn`, `Release`, `Discard`), `PoolStats` |
| **Results & codecs** | `Param`, `NoParams`, `ColDesc`, `ExecTag`, `Notification`, `Row`, `Rows`, `RowsIter`, `FormatUuid`, `ParseUuid`, `PgUsToTime`, `TimeToPgUs`, `Oid*` constants |
| **Errors & SQLSTATE** | `Error`, `PgError`, `BatchError`, `InvalidBatchLimit`, `BatchTooSmall`, `ServerError`, `SslRequired`, `AuthFailed`, `ScramFailed`, `Protocol`, `TypeMismatch`, `NoRows`, `TooManyRows`, `PoolClosed`, `PoolExhausted`, `InvalidUrl`, `CopyAborted`, `BadTxState`, `SqlState`, `IsUniqueViolation`, `IsForeignKeyViolation`, `IsSerializationFailure`, `IsDeadlock`, `IsTransient` |

### Checking column types

`ColDesc.Scalar()` classifies the server type identifier in constant time
without reading or retaining a value. The result is one of
`ScalarKind.Bool`, `Integer` (including OID), `Float`, `Text` (including
JSON and JSONB), `Bytes` (bytea) and `Other`. Check the original
`type_oid` for exact types such as NUMERIC and the calendar types.
The optional [sql Kit](../sql/README.md) uses this check before decoding
a projection, even for a SQL NULL or text-formatted result.

## Testing

Offline unit tests (RFC 1321 MD5, RFC 7677 SCRAM-SHA-256, SASLprep, binary/text codecs, `ParseUrl`, SQLSTATE, LRU cache) and deterministic `std.sim` full-protocol + concurrent pool tests run with zero external dependencies:

```sh
mk test kits/pg
```

To replay the UUID regressions and see each saved input, run `mk test --strict --show-output --run fuzz_pg_uuid kits/pg` from the repository root.

With `MK_PG_URL` set, run `mk test --strict --show-output --run PG-Live-Rows kits/pg` for a report over 8,192 generated rows and a check of server statement closure. A run without the variable returns early and supplies no live evidence.

To also run the live PostgreSQL integration suite and throughput benchmark, set `MK_PG_URL`:

```sh
MK_PG_URL="postgres://admin:admin@127.0.0.1:5433/mktest?sslmode=disable" mk test --release --show-output kits/pg
```
