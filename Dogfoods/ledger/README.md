# Ledger

Import a bank journal once, check it against a closing balance sheet and export exact amounts. The [example journal](cases/data/journal.csv) contains a rent payment, supplies, a refund and a duplicate expressed in a different time zone. Everything runs offline. The [package](pkg.mk) uses the config, sql, sqlite and intl Kits supplied with Mk.

## Run the example

Run these commands from this directory with a fresh `example.db`. Use a single process per database. For a compiler built outside the toolchain directory, set `MK_KITS` to the absolute path of the repository's `kits` directory.

```sh
mk run -- --db example.db --rounding half_even import cases/data/journal.csv
mk run -- --db example.db reconcile cases/data/closing.csv
mk run -- --db example.db audit
mk run -- --db example.db --locale de-DE statement
mk run -- --db example.db export
```

The first receipt reads `read 7, added 6, duplicates 1, rounded 1`. Repeating the import adds zero rows. The reconciliation reports `matched 10 balances`. Try changing the closing balance for `USD,studio` to `2410.63` in a copy of the sheet. Ledger lists the difference and exits with status 4.

For a single command, `import FILE --output statement` prints the statement after commit. The other output choices are `receipt` (default), `audit`, `export` and `balances`. Use `--db :memory:` for a throwaway import.

## What counts as the same transfer

The first nonblank CSV record must contain these seven fields in order.

```csv
id,posted_at,from,to,currency,amount,memo
wire-009,2024-02-29T23:05:06.000097+02:00,bank,studio,USD,2400.50,"February, rent"
```

- IDs and accounts start with an ASCII letter or digit. Further characters may also be `.`, `:`, `-` or `_`. Keys are case-sensitive and at most 64 bytes. The accounts must differ.
- Times use RFC 3339 with an offset and at most nine fractional digits. Mk stores UTC nanoseconds from `1677-09-21T00:12:43.145224192Z` through `2262-04-11T23:47:16.854775807Z`. Leap seconds are unsupported.
- Amounts are positive decimals with a signed 64-bit coefficient and up to 18 fractional digits. Use a point and omit grouping and exponents. EUR, GEL and USD have two places, JPY none and KWD three. Each currency has a gross limit of 9,223,372,036,854,775,807 minor units across all transfers. There is no currency conversion.
- By default a discarded nonzero digit rejects the file. With `half_even`, USD 10.125 becomes 10.12. With `half_away` it becomes 10.13. An amount that rounds to zero is invalid. Ledger keeps the exact original value and the rule actually needed.
- Fields use UTF-8. Memos can contain commas, doubled quotes and quoted line breaks. NUL is invalid. No normalization is applied to memo text.

A retry may change the UTC offset or add trailing zeros. A different value, account, memo, currency, instant or applied rounding rule for an existing ID rejects the entire import. The importer counts a rounded transfer once, on insertion.

## Check and export

`balances` writes a CSV file in byte order by currency and account. Supply an independently prepared file with the same [three columns](cases/data/closing.csv) to `reconcile`. Use one row per key in increasing order. Signed closing amounts must fit the currency scale exactly, regardless of import settings. A missing row differs from an account with zero balance.

`statement` displays the balances in the chosen locale. `export` writes [one JSON object per line](cases/export.out) in transfer ID order. Both amount fields are strings. The timestamp is UTC. Locale, file order and a later change in rounding policy leave these bytes unchanged.

`audit` checks migration history, SQLite's quick check, identifiers and original amounts, then compares decimal totals against both sides of the posting view. Use independent closing balances to catch a payment credited to the wrong account. Keep backups of the database and source files. These checks cannot establish who entered a transaction.

## Configuration and limits

Settings come from defaults, an explicit `--config` [TOML file](cases/data/workstation.toml), environment variables and command-line options, in increasing priority. Unknown file keys fail. `--show-sources` reports the winning sources without revealing their values. It opens no database.

| TOML key | Environment | Option | Default | Range or choices |
| --- | --- | --- | --- | --- |
| `db` | `LEDGER_DB` | `--db` | `ledger.db` | Nonempty local path or `:memory:` |
| `locale` | `LEDGER_LOCALE` | `--locale` | `en-US` | `en-US`, `de-DE`, `fr-FR`, `ja-JP` |
| `rounding` | `LEDGER_ROUNDING` | `--rounding` | `exact` | `exact`, `half_even`, `half_away` |
| `max_rows` | `LEDGER_MAX_ROWS` | `--max-rows` | 100,000 | 1 to 1,000,000 input records, including duplicates |
| `max_memo` | `LEDGER_MAX_MEMO` | `--max-memo` | 1,024 | 0 to 2,048 UTF-8 bytes |
| `memory` | `LEDGER_MEMORY` | `--memory` | 4 MiB | 4,096 to 67,108,864 bytes |

The command arena and its children share the memory limit. The importer reuses two 8 KiB buffers and resets row storage after each record. A CSV field is limited to 2,048 bytes and the row and its field index must fit the record buffer. The database holds up to one million transfers. Reconciliation reads up to two million balances with fields up to 64 bytes.

Argument parsing, the configuration reader (up to 1 MiB of file input), the runtime and SQLite's own allocations have separate storage. The writer requests a 512 KiB page cache. SQLite may use additional memory or temporary storage for sorting and grouping. A small command budget can fail even for a short input.

## Interrupt and retry

```sh
mk run -- --rounding half_even rehearse cases/data/journal.csv --after 4
mk test --strict --run Ledger
```

Rehearsal opens a separate simulated disk, loads four records and restarts before commit. The next session checks for zero transfers, imports the whole file and commits it. A third session reopens the database, checks both sides and repeats the file. Keep the source unchanged throughout. The drill is limited to 4,096 records and can require a larger memory budget for long memos.

Normal imports apply schema migrations in their own transaction. An invalid file can therefore leave an empty, initialized database. The data transaction starts before reading records and commits only after the input closes successfully. A transfer occupies one row and the posting view derives both legs. Reports use read-only connections. If a post-commit report cannot be written, retry the same file or rerun the report.

Exit status 0 means success. Status 1 covers I/O, memory, database and rehearsal errors. Status 2 means invalid settings or arguments. Status 3 identifies an invalid input record by its physical line. Status 4 indicates closing balance differences. Treat streamed output as incomplete if the command fails while reading or writing.

## Section 18 lines

```text
// prelude
Arena.NewIn(a: &Alloc): OutOfMemory!Arena from a
Arena.BytesUninit(&self, n: int): OutOfMemory!mut []u8
Arena.Dup(&self, s: str): OutOfMemory!str from self
Arena.Sub(&self): OutOfMemory!Arena
Arena.Reset(mut self) ends self
Arena.Free(self) ends self
Writer.Str(mut self, s: str): WriteError!void
// std.fs
fs.Open(io: Io, p: str): fs.Error!File
File.Reader(mut self, io: Io, buf: mut []u8): Reader from self, buf
File.Close(self, io: Io): fs.Error!void
File.Abandon(self)
// std.csv
Records.New(r: mut Reader, buf: mut []u8, o: &Options): Records from r, buf
Records.Next(mut self): csv.Error!?Record from self
Record.Len(&self): int
Record.Field(&self, i: int): ?str from self
Record.Line(&self): i64
// std.time
time.ParseRfc3339(s: str): ParseError!Time
Time.UnixNanos(self): i64
time.FromUnix(seconds: i64, nanos: i64): Time
Time.Format(&self, w: mut Writer): WriteError!void
// std.decimal
decimal.New(coefficient: i64, scale: int): InvalidScale!Decimal
decimal.Parse(s: str): Syntax|InvalidScale|Overflow!Decimal
Decimal.Coefficient(self): i64
Decimal.Scale(self): int
Decimal.Rescale(self, scale: int, mode: Rounding): InvalidScale|Overflow|Inexact!Decimal
Decimal.Add(self, other: Decimal): Overflow!Decimal
Decimal.Cmp(self, other: Decimal): int
Decimal.FormatInto(self, buf: mut [21]u8): str from buf
Decimal.Format(&self, w: mut Writer): WriteError!void
// std.mem
Limit.New(inner: &Alloc, max: int): Limit
Limit.Alloc(&self): &Alloc from self
// std.sim
Sim.New(a: &Arena, seed: u64): OutOfMemory!Sim from a
Sim.Io(&self): Io
Sim.Restart(mut self): Io
Sim.Free(self)
```
