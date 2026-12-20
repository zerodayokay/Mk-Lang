# Reading fragmented CSV

`csvread <rows> <step> <rounds> <seed>` imports a ledger of three UTF-8 fields per record. Build the input once per process. Each round starts a new reader at offset zero. A read copies at most `step` bytes, the caller's remaining buffer space or the remaining input, whichever is smallest. No files or sockets are involved.

Generate one splitmix64 word per row, starting from `seed` and adding the state increment before mixing. Select a row by the low six bits. All records end in CR LF. The table describes decoded values.

| Bits | Operation | Detail | Payment |
|---|---|---|---|
| 0 | invoice | `0123456789abcdef` repeated 512 times | net |
| 1–15 | refund | `a"b` followed by LF and `松` | card |
| 16–31 | fee | Empty | cash |
| 32–63 | sale | `Bristol, UK` | wire |

Quote every nonempty detail field. Double the quote inside the refund. The embedded line feed stays a single LF. Read all fields and check that the parser returned three fields per row and the requested row count. For each decoded field, start at one and add `(byte index + 1) * (byte value + 1)` for each zero-based byte index. Multiply this value by the field's one-based position across all rows of the pass. Sum the results across fields and rounds with 64-bit unsigned wraparound.

| Row | Records | Read cap | Bytes per pass | Invoices |
|---|---:|---:|---:|---:|
| `csvread-tiny` | 12 | 1 | 269 | 0 |
| `csvread-short` | 2,048 | 67 | 256,259 | 26 |
| `csvread-large` | 131,072 | 4,096 | 18,838,506 | 1,962 |

A one-byte cap splits every escape pair, every CR LF and every multibyte character. A full invoice spans more than two 4 KiB reads. These are caps on the source. Each standard library chooses how to buffer the stream and when to refill.

- Mk uses a `std.text.Source`, a 4 KiB reader buffer and a 16 KiB record buffer. It checks each field while the row is borrowed.
- Go sets `FieldsPerRecord` to three and enables `ReuseRecord` on `encoding/csv.Reader`. The input string goes through an `io.Reader` with the same read cap.
- C# uses the .NET `TextFieldParser` over a memory stream, enables quoted fields and disables whitespace trimming. It encodes the returned strings back into UTF-8 in a reusable buffer before computing the byte checksum.

Run `go run ./tools/bench verify csvread-tiny csvread-short csvread-large`. Quick inputs keep the same records, seed and read caps and use two passes. The checksums in [bench.json](bench.json) are checked independently in [records_test.go](../../../../tools/bench/records_test.go).
