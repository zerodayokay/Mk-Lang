// Why: a caller should be able to list or copy one file at a time and
// know whether the entire archive was valid.
// What: an ordered header and body protocol with a verified final index.
// How: pending entries must be consumed. A stream error is terminal and
// the final Next checks the trailer, including ZIP's central directory.

import std.hash
import std.text

/// A streaming archive reader. Holds the source exclusively. A failed
/// parse or copy ends the decoder. Discard it and any partial output.
export view struct Decoder {
    a: &Arena
    io: Io
    format: Format
    input: Input
    index: Index
    records: List[Record]
    pending: bool
    failed: bool
    done: bool
}

/// Start at byte zero of a standalone tar or ZIP stream. Check limits and
/// allocate the metadata index and one ZIP read-ahead buffer in a. Entry
/// bodies use a fixed buffer and temporary subarenas. No seek is needed.
export Decoder.New(
    a: &Arena, io: Io, src: mut Reader, format: Format, limits: Limits,
): Error!Decoder from a, src {
    try limits.Check(format)
    index := try Index.New(a, io, limits)
    n := if format == Format.Zip { Block } else { 0 }
    tail := try a.Slice[u8](n)
    input := Input(src, tail, start: n, limit: limits.wire, ..zero)
    return Decoder(a, io, format, input, index, records: List[Record].New(a), ..zero)
}

/// Read the next header. The name borrows this decoder until the next
/// mutable operation. Call Copy or Skip even for a directory. A pending
/// entry gives State and is still available. Only none confirms the end
/// of the archive, including its final directory, checksums and EOF.
export Decoder.Next(mut self): Error!?Entry from self {
    if self.pending || self.failed { fail Invalid(problem: Problem.State) }
    if self.done { return none }
    self.failed = true
    try Checkpoint(self.io)
    var scratch := try self.a.Sub()
    defer scratch.Free()
    if self.format == Format.Tar {
        if entry := try TarNext(&scratch, self.io, mut self.input) {
            try self.index.Register(entry)
        } else {
            self.done = true
        }
    } else {
        sig := try ReadSignature(mut self.input)
        if sig == Local {
            r := try ZipLocal(&scratch, mut self.input, mut self.index)
            try self.records.Push(r)
        } else {
            try ZipDirectory(
                &scratch,
                self.io,
                mut self.input,
                mut self.index,
                self.records.ItemsMut(),
                sig,
            )
            self.done = true
        }
    }
    self.failed = false
    if self.done { return none }
    self.pending = true
    return some(self.index.At(self.index.entries.Len() - 1))
}

/// Stream the pending body to w. Check its size, padding and any CRC.
/// Return the decoded length. Bytes sent before a failure cannot be
/// retracted. The caller flushes w. Work is proportional to bytes read
/// and decoded. A missing body gives State without moving the source.
export Decoder.Copy(mut self, w: mut Writer): Error!int {
    if !self.pending || self.failed { fail Invalid(problem: Problem.State) }
    self.failed = true
    try Checkpoint(self.io)
    i := self.index.entries.Len() - 1
    declared := self.index.entries.Items()[i].size
    var body := Body(
        declared,
        checksum: self.format == Format.Zip,
        crc: hash.Crc32State.New(),
        ..zero
    )
    if self.format == Format.Tar {
        size := declared else fail Invalid(problem: Problem.Size)
        try body.Stored(self.io, mut self.index.budget, mut self.input, w, size)
        try ReadPad(mut self.input, size)
    } else {
        var scratch := try self.a.Sub()
        defer scratch.Free()
        try CopyZip(&scratch, self.io, mut self.index.budget, mut self.input, w,
            mut body, mut self.records.ItemsMut()[i])
    }
    self.index.entries.ItemsMut()[i].size = some(body.count)
    self.pending = false
    self.failed = false
    return body.count
}

/// Consume and validate one entry without keeping its contents. This
/// enforces the same decoded limits and checksums as Copy.
export Decoder.Skip(mut self): Error!int {
    var b: [1]u8 = [0]
    var discard := text.Capped.New(mut b[..0])
    var w := discard.Writer()
    return try self.Copy(mut w)
}

/// Return finalized metadata by zero-based stream order after Next has
/// returned none. An out-of-range index gives none. A call before full
/// validation gives State. O(name length), borrowing from this decoder.
export Decoder.At(&self, i: int): Invalid!?Entry from self {
    if !self.done { fail Invalid(problem: Problem.State) }
    if i < 0 || i >= self.index.entries.Len() { return none }
    return some(self.index.At(i))
}
