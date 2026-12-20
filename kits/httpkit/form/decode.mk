// Why: fields can be larger than memory and delimiters can cross a read.
// What: a forward-only multipart/form-data decoder.
// How: keep one 8 KiB window and a reusable header buffer. Leave a
// candidate delimiter in the window until its suffix confirms the match.

import std.text

/// Reading and validating a form can stop at a limit, a source error or
/// cancellation. Copy also reports the destination's WriteError.
export type InputError = Invalid | Canceled | ReadError

/// Visit a header with Next, then consume its body with Copy or Skip.
/// Discard the decoder on any stream error. Earlier output is a prefix.
export view struct Decoder {
    src: mut Reader
    io: Io
    boundary: str
    limits: Limits
    head: mut []u8
    data: mut []u8
    start: int
    end: int
    fetched: int
    count: int
    total: int
    pending: bool
    closing: bool
    done: bool
    failed: bool
}

/// Borrow one complete HTTP body and boundary. Use a body reader limited
/// to this message. The final Next checks EOF. Reserve limits.headers
/// bytes (at most 65536) and an 8192-byte window in a. No per-part
/// allocation, seek or source read. Checks the limits and boundary first.
export Decoder.New(
    a: &Arena, io: Io, src: mut Reader, boundary: str, limits: Limits,
): Invalid|OutOfMemory!Decoder from a, src, boundary {
    try limits.Check()
    try CheckBoundary(boundary)
    data := try a.Slice[u8](8192)
    head := try a.Slice[u8](limits.headers)
    return Decoder(src, io, boundary, limits, data, head, ..zero)
}

// Only called with a small nonzero lookahead. A final probe can read one
// byte beyond the wire bound to distinguish exact exhaustion from excess.
Decoder.Ensure(mut self, need: int): InputError!bool {
    if self.end - self.start >= need { return true }
    if self.start != 0 {
        kept := self.end - self.start
        for i in 0..kept { self.data[i] = self.data[self.start + i] }
        self.start = 0
        self.end = kept
    }
    for self.end < need {
        try Checkpoint(self.io)
        remaining := self.limits.wire - self.fetched
        room := self.data.Len() - self.end
        want := if remaining < room { remaining + 1 } else { room }
        got := try self.src.Read(mut self.data[self.end..self.end + want])
        if got == 0 { return false }
        if got > remaining { fail Invalid(problem: Problem.Limit) }
        self.end += got
        self.fetched += got
    }
    return true
}

Decoder.Has(&self, offset: int, text: str): bool {
    for i, c in text.AsBytes() {
        if self.data[self.start + offset + i] != c { return false }
    }
    return true
}

Decoder.First(mut self): InputError!void {
    n := self.boundary.Len() + 2
    if !try self.Ensure(n + 2) { fail Invalid(problem: Problem.Truncated) }
    if !self.Has(0, "--") || !self.Has(2, self.boundary) { fail Invalid(problem: Problem.Boundary) }
    if self.Has(n, "--") {
        self.closing = true
    } else if !self.Has(n, "\r\n") {
        fail Invalid(problem: Problem.Boundary)
    }
    self.start += n + 2
}

Decoder.Finish(mut self): InputError!void {
    if try self.Ensure(1) {
        if !try self.Ensure(2) || !self.Has(0, "\r\n") { fail Invalid(problem: Problem.Trailing) }
        self.start += 2
        if try self.Ensure(1) { fail Invalid(problem: Problem.Trailing) }
    }
    self.done = true
}

Decoder.HeaderBytes(mut self): InputError!int {
    var n := 0
    for n < self.head.Len() {
        if !try self.Ensure(1) { fail Invalid(problem: Problem.Truncated) }
        self.head[n] = self.data[self.start]
        self.start += 1
        n += 1
        if n >= 4 && self.head[n - 4] == 13 && self.head[n - 3] == 10 &&
            self.head[n - 2] == 13 && self.head[n - 1] == 10 { return n - 4 }
    }
    fail Invalid(problem: Problem.Limit)
}

/// Borrow a header until the next mutable operation. Call Copy or Skip
/// before advancing. A pending body gives State without losing it. Only
/// none confirms the final delimiter and EOF. Header work is linear in
/// the bytes read. Errors other than a pending body are terminal.
export Decoder.Next(mut self): InputError!?Header from self {
    if self.failed || self.pending { fail Invalid(problem: Problem.State) }
    if self.done { return none }
    self.failed = true
    try Checkpoint(self.io)
    if self.count == 0 { try self.First() }
    if self.closing {
        try self.Finish()
        self.failed = false
        return none
    }
    if self.count >= self.limits.parts { fail Invalid(problem: Problem.Limit) }
    n := try self.HeaderBytes()
    line := str.From(self.head[..n]) else fail Invalid(problem: Problem.Header)
    h := try ReadHeader(line, self.limits.headers)
    self.count += 1
    self.pending = true
    self.failed = false
    return some(h)
}

// Check every candidate in the current window before issuing a write.
// This also keeps a long sequence of carriage returns in a single chunk.
Decoder.Delimiter(&self, offset: int): bool {
    end := offset + 4 + self.boundary.Len()
    return self.Has(offset, "\r\n--") && self.Has(offset + 4, self.boundary) &&
        (self.Has(end, "--") || self.Has(end, "\r\n"))
}

/// Send a pending body to w and return its length. The caller flushes w.
/// Charge both byte limits before every write. Scan in linear time for
/// a fixed boundary. A missing body gives State without consuming input.
/// Discard partial output on a stream error or cancellation.
export Decoder.Copy(mut self, w: mut Writer): InputError|WriteError!int {
    if self.failed || !self.pending { fail Invalid(problem: Problem.State) }
    self.failed = true
    var size := 0
    look := 6 + self.boundary.Len()
    for {
        try Checkpoint(self.io)
        if !try self.Ensure(1) { fail Invalid(problem: Problem.Truncated) }
        if self.data[self.start] == 13 && !try self.Ensure(look) {
            fail Invalid(problem: Problem.Truncated)
        }
        var stop := self.start
        for stop < self.end {
            if self.data[stop] == 13 &&
                (self.end - stop < look || self.Delimiter(stop - self.start)) { break }
            stop += 1
        }
        if stop == self.start {
            self.closing = self.Has(look - 2, "--")
            self.start += look
            break
        }
        n := stop - self.start
        if n > self.limits.part - size || n > self.limits.total - self.total {
            fail Invalid(problem: Problem.Limit)
        }
        try w.Bytes(self.data[self.start..stop])
        self.start = stop
        self.total += n
        size += n
    }
    self.failed = false
    self.pending = false
    return size
}

/// Consume one body with the same checks and charges as Copy. Returns
/// the discarded length. No allocation and no retained body data.
export Decoder.Skip(mut self): InputError|WriteError!int {
    var bytes: [1]u8 = [0]
    var sink := text.Capped.New(mut bytes[..0])
    var w := sink.Writer()
    return try self.Copy(mut w)
}
