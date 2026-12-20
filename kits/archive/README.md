# archive

Streaming tar and ZIP creation, listing and extraction with explicit resource limits.

Use `mk install --kit archive` or add `pkg.Dep(name: "archive", kit: "archive")` to your package. This safe Mk Kit works over a `Reader` or `Writer` and caller-provided `Io`. It needs no seek, C library or temporary file. The [pack commands](../../Dogfoods/pack/README.md#interchange-archives) show file and directory operations.

## Write and verify a ZIP stream

```mk
import archive
import std.text

test "Archive client validates the directory and copies one body" (sys: &System) {
    a := sys.arena
    limits := archive.Limits.Default()
    var bytes: [1024]u8 = Zero()
    var target := text.Capped.New(mut bytes)
    {
        var w := target.Writer()
        var enc := try archive.Encoder.New(a, sys.io, mut w, archive.Format.Zip, limits)
        onerr enc.Abandon()
        var source := Reader.Of(b"hello")
        try enc.Add(archive.Entry.File("notes/hello.txt", none), mut source)
        try enc.Finish()
    }
    Assert(target.Dropped() == 0)
    var r := Reader.Of(target.Bytes())
    var d := try archive.Decoder.New(a, sys.io, mut r, archive.Format.Zip, limits)
    entry := (try d.Next()).Must()
    Assert(entry.name == "notes/hello.txt" && entry.size.IsNone())
    var copy: [5]u8 = Zero()
    var body := text.Capped.New(mut copy)
    var w := body.Writer()
    Assert(try d.Copy(mut w) == 5)
    Assert((try d.Next()).IsNone())
    Assert((try d.At(0)).Must().size.Must() == 5)
    Assert(str.From(body.Bytes()).Must() == "hello")
}
```

The [offline client](../../tests/programs/kit_archive/tests_client.mk) runs this example after relocation. `text.Capped` discards excess bytes. Check `Dropped()` before reading back a bounded in-memory archive.

## Stream contracts

- `Encoder.New` takes exclusive access to the output. `Add` copies the name and reads the source through EOF. Supply an empty source for `Entry.Directory`. A declared length must match the input exactly. A ZIP file with `size: none` gets its length from the stream. `Store` writes an uncompressed ZIP file when you know the length and CRC-32 in advance. The writer checks both.
- `Finish` emits the final records and flushes the output. It consumes the linear encoder on success. Use `onerr enc.Abandon()` for every failure, including a failed final flush. Abandon releases the writer without flushing or undoing earlier writes.
- `Decoder.New` borrows one standalone stream. `Next` yields a header whose name is valid up to the next mutable operation. `Copy` sends that body to your writer and returns the decoded length. You flush your writer. `Skip` performs the same checks and charges the same budgets. Use one of them for each entry, including empty directories.
- Calling `Next` before consuming the previous body or `Copy` without a current entry returns `Invalid(Problem.State)` without advancing. After an input, output, cancellation or format error discard the decoder and any partial result. The source can already have advanced beyond the failing field.
- Only a successful `Next` returning `none` verifies the entire archive. At that point `At(i)` returns the final metadata in stream order, including deferred lengths and available permissions. An index outside the range yields `none`. Use this final pass before publishing names or retaining output. The stream APIs can expose a prefix before any error, including a central directory error.
- The Kit checks cancellation between chunks and entries, even in memory. A canceled checkpoint yields `Canceled`. A reader or writer can report a cancellation as `ReadError` or `WriteError`. Standard file errors pass through the tree operations.

## Limits and storage

| Field of `Limits.Default()` | Default | Meaning |
| --- | ---: | --- |
| `entries` | 8,192 | Explicit files and directories, up to 65,534 |
| `name` | 1,024 | UTF-8 bytes in a relative path, up to 4,096 |
| `names` | 8 MiB | Sum of accepted path lengths |
| `depth` | 32 | Components per path, up to 128 |
| `file` | 256 MiB | Decoded bytes per file |
| `total` | 512 MiB | Sum of decoded body lengths |
| `wire` | 1 GiB | Complete archive including padding and comments |

Zero is a real bound. Negative values and excessive field limits fail before any header. ZIP wire and per-file limits cannot exceed 4,294,967,294 bytes. A final EOF probe can consume one byte past the wire budget. A buffered source can fetch additional bytes. A decoder never sends bytes past a decoded limit to the destination.

The arena holds a growable byte buffer of names, a keyed component index, per-entry metadata, and a record per ZIP file or directory. Retained storage grows with names, components and entries. No payload is kept. Tar streams use 512-byte records. A ZIP reader holds an additional 16 KiB read-ahead buffer. File bodies use a 16 KiB transfer buffer, and each compressor or inflater uses a temporary subarena released at the entry boundary. Extension fields are bounded to 64 KiB each. The source tree walk keeps one open directory and one scratch arena per level. Use `Arena.NewIn` over a bounded allocator to cap all backing allocations separately from the stream budgets.

## Filesystem policy

`CreateTree` writes the contents of a stable directory in filesystem traversal order, without the root name. Keep the output outside that tree. Links, devices and other special objects fail. A changing file can yield a size error. A same-size concurrent write is outside the contract.

`Extract` requires a new root under an existing trusted parent. Keep exclusive control of that namespace and its ancestors throughout extraction. Each new component uses exclusive creation. Existing roots remain untouched. The operation cannot defend against a concurrent process renaming or replacing path components. On error it closes the file and attempts to remove the tree it created with cancellation disabled. A cleanup error can leave files. Use a separate staging directory and publish it after success when consumers need an atomic switch.

`CheckPath` accepts relative UTF-8 paths with forward slashes and components of at most 255 bytes. It rejects empty names, dot components, control bytes, drive and stream separators, backslashes, trailing spaces or dots, Windows device names and characters reserved in Windows filenames. The index rejects exact duplicates, ASCII case aliases, files used as parents and directory replacements. An implicit parent may later have one explicit directory entry. Unicode normalization and non-ASCII case equivalence depend on the volume. Exclusive creation still rejects unexpected collisions.

`Entry.modified` uses Unix seconds. `Entry.permissions` exposes only the nine ordinary Unix bits. `Metadata.Ignore` leaves the host defaults. `Metadata.Times` applies recorded modification times after validation. Neither setting restores permission bits, ownership, special bits, links or extended attributes.

## Supported records

**Tar** uses ustar octal fields, a name and optional prefix, per-file PAX paths for longer names, and two zero end blocks. The reader also accepts GNU long names, PAX size and nonnegative modification time overrides, and selected descriptive PAX fields. It truncates fractional seconds and rejects unsupported extensions, negative or base-256 numeric fields, sparse files and links. Trailing padding must consist of whole zero blocks. The default file and directory modes are 0644 and 0755. Unspecified modification time is the Unix epoch.

**ZIP** uses single-disk ZIP32, stored or raw DEFLATE entries, UTF-8 or ASCII names and signed or unsigned data descriptors. A stored body with a descriptor has no end code. The reader recognizes a possible boundary by lengths, running CRC and the next record signature, then verifies every local record against the final directory by offset. Ambiguous input may be rejected. Use `Store` with known sizes for unambiguous stored output. Central records may be reordered. Unsupported features include ZIP64, encryption, split archives, alternate names, unsupported extra fields and Unix link types. The reader verifies CRC-32, sizes, flags, name, offset, directory count and end position. CRC-32 detects corruption and provides no proof of origin.

DOS dates use UTC here and have two-second resolution. The writer includes an extended timestamp when the seconds fit signed 32 bits. Missing dates use 1980-01-01. The writer rejects dates outside the representable range. The reader accepts an absent DOS stamp and prefers extended timestamps when present.

## Verification

Run `mk test --strict -j 2 --run Archive kits/archive` and `mk test --strict -j 2 --run fuzz_archive_stream kits/archive`. The replay compares admission and metadata across two input partitions. The pack cases also read archives made with Python's tarfile and zipfile. [The ZIP fixture generator](../../Dogfoods/pack/cases/data/tar/interchange.py) writes to a pipe so lengths arrive after the bodies.
