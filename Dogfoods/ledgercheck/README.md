# ledgercheck

Reconcile an ordered stream of paired postings and compare receipts across
CSV producers. The executable uses only public Mk modules. Run from here
with `mk run -- sample 2` to inspect a four-row sample. With the built
binary on PATH, try the following pipelines.

```sh
ledgercheck sample 200 packed | ledgercheck receipt
ledgercheck sample 20 | ledgercheck balances GEL
ledgercheck stress 8192 1
```

## Input

Require the exact header `sequence,account,currency,cents,details`. Each
transfer occupies two adjacent records, debit then credit, with contiguous
sequences starting at 1. Use accounts AC000 to AC999, currencies EUR, GEL
or USD, and signed decimal cents with no leading zeros or plus. A transfer
moves 1 to 1,000,000,000 cents between distinct accounts in one currency.
The header alone is valid. At most one million transfers fit.

Details are a JSON object with integer `reference` starting at 1 and
advancing once per pair, a nonempty string `memo` and optional boolean
`urgent`. Absent and null flags mean false. Refuse duplicate and unknown
keys. Both halves need the same reference, priority and NFC-equivalent
memo. Memos allow up to 256 bytes before and after normalization and
exclude ASCII controls. A `z:` prefix selects unpadded base64url of one
zlib stream containing that JSON. Allow 8192 bytes per CSV field and
4096 bytes per decoded object. The CSV library reports physical start lines,
even after a record with embedded newlines.

## Commands and exit status

- `check` prints totals plus a digest. `receipt` emits JSON with zero
  buckets for inactive currencies.
- `balances [EUR|GEL|USD]` prints CRLF CSV in currency and account order.
  An active account is one account and currency combination with postings.
- `verify SHA256` takes 64 hex digits. Prints `match` on equality or
  `different` and exits 1 on mismatch. The public digest detects changes
  given a trusted reference. It provides no authentication.
- `sample PAIRS [packed]` generates up to 100,000 pairs. The two memo
  spellings deliberately differ on ordinary transfers.
- `stress PAIRS CHUNK` reconciles up to one million generated transfers in
  reads of 1 to 16,384 bytes. Its independent encoder changes JSON member
  order, escapes and optional flags. Its reader stages one pair at a time.

Success exits 0. Usage errors exit 2, bad journals 3, I/O errors 4 and
allocation failure 5. Input commands wait for a valid end of stream before
writing any report. Diagnostics contain no user field values. All commands
run with a 4 MiB arena allocator budget, checked for outstanding allocations
on exit. Stacks and host I/O buffers are outside that budget. Scratch
allocations are reset after each record.

## Reproducing the cases

Run `go run ./tools/dogfood run -only ledgercheck` from the repository
root. The stream cases compare independent expected counts, totals and
hashes, including the same 257 transfers at five read sizes. The digest
starts with ASCII `ledgercheck-v1` and LF. For each pair append the
following little-endian integers in order, without alignment padding,
then the raw 32 bytes of SHA-256 of the NFC memo in UTF-8.

| Member | Bytes |
| --- | --- |
| reference | 8 |
| positive cents | 8 |
| numeric source account | 2 |
| numeric destination account | 2 |
| currency (EUR 0, GEL 1, USD 2) | 1 |
| urgent (false 0, true 1) | 1 |

Hash the entire stream with SHA-256. The cases use an independent Python
oracle with `struct.pack("<QQHHBB", ...)`, `unicodedata.normalize` and
`hashlib`. The packed input fixture uses Python's zlib encoder. The
fixtures themselves require no Python at test time.

## Section 18 lines

```text
// std.csv
Records.New(r: mut Reader, buf: mut []u8, o: &Options): Records from r, buf
Records.Next(mut self): csv.Error!?Record from self
Record.Field(&self, i: int): ?str from self
Record.Line(&self): i64
csv.WriteRecord(w: mut Writer, values: []str, o: &Options): WriteError!void

// std.text
text.Normalize(a: &Arena, s: str, form: Form): OutOfMemory!str from a

// std.json
json.Codec(g: mut Gen, t: Type)
nosuspend noalloc DecodeOptions.Default(): DecodeOptions

// std.regex
regex.Matcher(g: mut Gen, t: Type, pattern: str)

// std.encoding
encoding.Base64Encode(a: &Arena, data: []u8, alphabet: Alphabet): OutOfMemory!str from a
encoding.Base64Decode(a: &Arena, s: str, alphabet: Alphabet): encoding.Error|OutOfMemory![]u8 from a
encoding.HexEncode(a: &Arena, data: []u8): OutOfMemory!str from a
encoding.HexDecode(a: &Arena, s: str): encoding.Error|OutOfMemory![]u8 from a

// std.compress
compress.Zlib(a: &Arena, data: []u8): OutOfMemory![]u8 from a
compress.Unzlib(a: &Arena, data: []u8, limit: int): compress.Error![]u8 from a

// std.hash
hash.Sha256(data: []u8): [32]u8
Sha256State.New(): Sha256State
Sha256State.Bytes(mut self, data: []u8)
Sha256State.Sum(self): [32]u8

// std.mem
Limit.New(inner: &Alloc, max: int): Limit
Limit.Alloc(&self): &Alloc from self
Limit.Bytes(&self): int
```
