# Which libraries do the applications need?

The Kit catalog grows when an application needs a shared contract. A review of 25 [Dogfood](../../Dogfoods/) manifests found a repeated need for allocation tests. The other candidates below have useful properties, but no caller yet needs their full data model. The measurements describe small experiments with Mk 0.14.1 on x86-64 Windows. Development, native and release builds gave the same results. Byte counts measure storage only.

## Allocation failure tests

The [archive](../../kits/archive/README.md), [config](../../kits/config/README.md) and [sandbox](../../kits/sandbox/README.md) tests now share [`testing.CheckAllocations`](../std/testing.md#allocation-failures). It belongs next to the existing testing helpers. A separate Kit would add a dependency to exercise operations that already use `std.mem`.

For each allocation or growing resize, rebuild the initial state, refuse that request, check the result and any retry, then release the storage. Repeat with all later requests refused too. The helper checks for leaks after each call and requires a final run that reached no refusal. The caller still checks the meaning of the result. A successful fallback can conceal a failed request.

The tar, ZIP, TOML and policy fixtures reached 9, 21, 7 and 1 refusal points respectively in each mode. The TOML case reached 437,808 live bytes on an uninterrupted run and 491,040 across the runs with retries. Budget for the highest observed live storage across **all** runs.

## Record formats

The [ledger export](../../Dogfoods/ledger/cases/export.out) has nine text fields in a fixed order. Keeping both `amount` and `original` as UTF-8 preserves the distinction between `12.50` and `12.5`. Each trial read JSON Lines, reset a temporary arena per row and encoded the fields with [`std.binary`](../std/binary.md). The input limit was 1 MiB and 4,096 rows. Each field had a 65,535-byte limit. A complete binary record had to fit in 65,536 bytes before writing a little-endian four-byte length and its contents.

| Data | JSON Lines | CBOR | MessagePack | Protobuf |
|---|---:|---:|---:|---:|
| Six exported rows | 1,057 | 858 | 856 | 544 |
| 23 rows at length boundaries | 135,479 | 134,754 | 134,742 | 133,538 |
| 4,096 generated rows | 934,247 | 801,951 | 800,259 | 584,040 |

Sizes include the newline or length on each record. The [CBOR](https://www.rfc-editor.org/rfc/rfc8949.html) and [MessagePack](https://github.com/msgpack/msgpack/blob/master/spec.md) writers used definite maps, the original key order and the shortest applicable text lengths. The [Protobuf](https://protobuf.dev/programming-guides/encoding/) trial assigned field numbers 1 through 9 in export order. It set every optional string in a generated proto2 descriptor, including empty strings.

To reproduce the data, cycle the six rows in order from index zero. For the boundary batch set the memo to ASCII `m` repeated 0, 1, 22, 23, 24, 25, 30, 31, 32, 33, 126, 127, 128, 129, 254, 255, 256, 257, 16,382, 16,383, 16,384, 16,385 and 64,400 times. For the larger batch set the ID to `Ref-` followed by a five-digit decimal index. Append `é` to the original memo as many times as the next `randrange(50)` from Python 3.13's `random.Random(383384)`. Use compact UTF-8 JSON with a trailing LF on every line.

Python's cbor2 6.3.0, msgpack 1.2.4 and protobuf 7.37.1 matched the Mk bytes and decoded all 4,125 records per format. Each writer rejected missing and mistyped fields, oversized fields and records, excess input and excess rows. This checks one projection. It leaves general nested values, optional-field evolution, unknown fields and arbitrary input decoders open.

Keep JSON Lines for the ledger. The binary maps would require a second import contract without a peer that reads either format. Protobuf saved the most bytes, but the field numbers would need a permanent registry and [compatibility rules](https://protobuf.dev/programming-guides/proto3/). Revisit schema generation with a versioned schema and an independently deployed reader.

## Column storage

A second trial projected just `currency` and `amount`. Each column stored a little-endian 32-bit row count, one 32-bit end offset per value and concatenated UTF-8. Reading each slice back in Python verified every value and the final length.

| Data | Two-field JSON Lines | Two columns |
|---|---:|---:|
| Six exported rows | 217 | 105 |
| 4,096 generated rows | 148,140 | 66,228 |

Writing the same two strings row by row with 32-bit lengths costs eight bytes less than the two columns. Most of the saving comes from dropping repeated keys. The ledger already groups indexed rows in SQLite and streams its export. Revisit columns when a caller needs repeated scans of a subset of fields. The trial omits validity bitmaps, mixed physical types and [Arrow interchange](https://arrow.apache.org/docs/format/Columnar.html).

## Other compression formats

The following streams decoded back to the input bytes with independent readers for the Mk writers. The comparison uses default one-shot settings for Mk's `Zlib`, `ZstdCompress` and `BrotliCompress`, Python's [LZ4 frame](https://github.com/lz4/lz4/blob/dev/doc/lz4_Frame_format.md) package 4.4.5 and its standard `lzma` and `bz2` modules.

| Input | Bytes | zlib | Zstandard | Brotli | LZ4 frame | XZ | bzip2 |
|---|---:|---:|---:|---:|---:|---:|---:|
| Generated ledger | 934,247 | 24,990 | 31,617 | 23,211 | 52,935 | 20,808 | 16,044 |
| [pack text](../../Dogfoods/pack/cases/data/tree/src/big.txt) | 262,893 | 10,472 | 4,212 | 4,531 | 20,597 | 2,900 | 5,244 |
| [pack binary](../../Dogfoods/pack/cases/data/tree/src/noise.bin) | 98,304 | 98,342 | 65,566 | 98,311 | 98,331 | 65,740 | 48,520 |

The binary fixture has compressible structure. XZ wins on the text and bzip2 on the other two files. These settings do not equalize CPU work, window sizes or decoder memory. Keep the current codecs until a consumer supplies a file compatibility requirement or a specific time and memory budget.

## Reachability and audio

The [raft simulator](../../Dogfoods/raft/src/cluster/network.mk) partitions up to 13 endpoints into two groups. A 13-row bit matrix closed transitively gave the same 1,384,448 pair decisions as independent breadth-first searches over all 8,192 partitions. The matrix takes 26 bytes. The current 13 group bytes and one equality check answer the question directly. A routing workload with arbitrary edges or path queries would justify another look.

A narrow [RIFF WAVE](https://learn.microsoft.com/en-us/windows/win32/xaudio2/resource-interchange-file-format--riff-) reader accepted a 44-byte header and stereo 48 kHz signed 16-bit PCM. It widened both samples to 32 bits before averaging toward zero and emitted mono samples through a 4 KiB buffer. Pairing every left sample with each right-channel extreme matched Python for 131,072 frames. Fourteen malformed or unsupported inputs were rejected. No application exercises device selection, deadlines, resampling, optional chunks or playback. Defer the audio API until those requirements can be checked on a real consumer.
