// Why: tar and ZIP must work with pipes and file-sized inputs.
// What: a linear encoder with a single finish point and an error path.
// How: own the writer loan and central index. Each body uses a disposable
// subarena and a bounded output adapter around the same destination.

import std.compress
import std.hash

/// Streaming archive creation. The encoder holds the writer exclusively.
/// Finish it once on success and Abandon it after any error. Neither
/// action closes the caller's destination.
export linear view struct Encoder {
    a: &Arena
    io: Io
    format: Format
    out: mut Writer
    cursor: mut Position
    index: Index
    records: List[Record]
}

/// Start an empty archive. The metadata arena retains copied paths, their
/// component index and one record per ZIP entry. No body is retained.
/// Construction checks limits, seeds the index and writes nothing.
export Encoder.New(
    a: &Arena, io: Io, out: mut Writer, format: Format, limits: Limits,
): Error!Encoder from a, out {
    try limits.Check(format)
    pos := try a.Put(Position(limit: limits.wire, ..zero))
    index := try Index.New(a, io, limits)
    return Encoder(a, io, format, out, cursor: pos, index, records: List[Record].New(a))
}

/// Append one entry. The source must end at the declared size when present.
/// Directories require an empty source. Tar files require a size. ZIP files
/// use raw DEFLATE and may omit the size. The body is streamed through
/// fixed scratch. A failure can leave a prefix in the destination and
/// makes every later write fail. The entry's name is copied into the arena.
export Encoder.Add(mut self, entry: Entry, src: mut Reader): Error!void {
    try self.WriteEntry(entry, src, none)
}

/// Append an uncompressed ZIP file with a known size and CRC-32. Checks
/// both while streaming. This avoids both a compressor and a second pass
/// when the caller already knows the checksum. Same error contract as Add.
export Encoder.Store(mut self, entry: Entry, crc: u32, src: mut Reader): Error!void {
    try self.WriteEntry(entry, src, some(crc))
}

Encoder.WriteEntry(mut self, entry: Entry, src: mut Reader, crc: ?u32): Error!void {
    if self.cursor.failed { fail Invalid(problem: Problem.State) }
    self.cursor.failed = true
    try Checkpoint(self.io)
    if crc.IsSome() && (self.format != Format.Zip || entry.kind != Kind.File) {
        fail Invalid(problem: Problem.Unsupported)
    }
    try self.index.Register(entry)
    var scratch := try self.a.Sub()
    defer scratch.Free()
    var output := Output(dst: mut self.out, cursor: mut self.cursor)
    if self.format == Format.Tar {
        try TarHeader(&scratch, mut output, entry)
        info := try WriteBody(
            &scratch,
            self.io,
            mut self.index.budget,
            src,
            mut output,
            entry.size,
            false,
        )
        try WritePad(mut output, info.size)
    } else {
        var r := try ZipHeader(mut output, entry, crc)
        start := output.cursor.pos
        info := try WriteBody(
            &scratch,
            self.io,
            mut self.index.budget,
            src,
            mut output,
            entry.size,
            r.method == 8,
        )
        if value := crc {
            if info.crc != value { fail Invalid(problem: Problem.Checksum) }
        }
        r.compressed = output.cursor.pos - start
        r.size = info.size
        r.crc = info.crc
        if r.flags & HasDescriptor != 0 { try WriteDescriptor(mut output, r) }
        try self.records.Push(r)
    }
    self.cursor.failed = false
}

/// Write both tar end blocks or the ZIP central directory and flush the
/// writer. Consumes the encoder on success. On failure call Abandon.
/// Work is proportional to the final records and names.
export Encoder.Finish(self): Error!void {
    if self.cursor.failed { fail Invalid(problem: Problem.State) }
    self.cursor.failed = true
    try Checkpoint(self.io)
    var output := Output(dst: mut self.out, cursor: mut self.cursor)
    if self.format == Format.Tar {
        end: [1024]u8 = Zero()
        try output.Send(&end)
    } else {
        try ZipEnd(self.io, mut output, &self.index, self.records.Items())
    }
    try output.dst.Flush()
    Encoder(..) := self
}

/// Release the writer without emitting or flushing any bytes. This does
/// not retract earlier writes. Discard the partial output. O(1).
export Encoder.Abandon(self) {
    Encoder(..) := self
}

struct Summary {
    size: int
    crc: u32
}

WriteBody(
    a: &Arena, io: Io, budget: mut Budget, src: mut Reader,
    output: mut Output, declared: ?int, compressing: bool,
): Error!Summary {
    var empty: [1]u8 = [0]
    var w := (&Sink).Writer(output, mut empty[..0])
    info := Emit(a, io, budget, src, mut w, declared, compressing) else e {
        if output.cursor.limited { fail Invalid(problem: Problem.Limits) }
        fail e
    }
    return info
}

Emit(
    a: &Arena, io: Io, budget: mut Budget, src: mut Reader,
    w: mut Writer, declared: ?int, compressing: bool,
): Error!Summary {
    if compressing {
        var z := try compress.Encoder.New(a, compress.Framing.Raw, 1)
        onerr z.Abandon()
        var stream := some(mut z)
        info := try PumpBody(io, budget, src, w, declared, mut stream)
        try z.Finish(w)
        return info
    }
    var raw: ?mut compress.Encoder = none
    return try PumpBody(io, budget, src, w, declared, mut raw)
}

PumpBody(
    io: Io, budget: mut Budget, src: mut Reader, w: mut Writer,
    declared: ?int, z: mut ?mut compress.Encoder,
): Error!Summary {
    var buf: [Block]u8 = Zero()
    var sum := hash.Crc32State.New()
    var count := 0
    for {
        try Checkpoint(io)
        want := budget.Want(count, declared, buf.Len())
        n := try src.Read(mut buf[..want])
        if n == 0 { break }
        if size := declared {
            if n > size - count { fail Invalid(problem: Problem.Size) }
        }
        try budget.Charge(count, n)
        count += n
        sum.Bytes(buf[..n])
        if enc := mut *z {
            try enc.Write(w, buf[..n])
        } else {
            try w.Bytes(buf[..n])
        }
    }
    if size := declared {
        if count != size { fail Invalid(problem: Problem.Size) }
    }
    return Summary(size: count, crc: sum.Sum())
}
