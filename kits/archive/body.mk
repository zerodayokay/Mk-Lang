// Why: ZIP records can declare lengths after a body and buffered reads
// may already include the next header.
// What: checked payload copying for stored and deflated files.
// How: charge before writing. Check the exact CRC and sizes, returning any
// read-ahead to the input in original order. Skip follows this same path.

import std.compress
import std.hash

struct Body {
    declared: ?int
    count: int
    crc: hash.Crc32State
    checksum: bool
}

Body.Send(mut self, budget: mut Budget, w: mut Writer, data: []u8): Error!void {
    if size := self.declared {
        if data.Len() > size - self.count { fail Invalid(problem: Problem.Size) }
    }
    try budget.Charge(self.count, data.Len())
    self.count += data.Len()
    if self.checksum { self.crc.Bytes(data) }
    try w.Bytes(data)
}

Body.Stored(
    mut self,
    io: Io,
    budget: mut Budget,
    input: mut Input,
    w: mut Writer,
    size: int,
): Error!void {
    var buf: [Block]u8 = Zero()
    for self.count < size {
        try Checkpoint(io)
        left := size - self.count
        n := if left < buf.Len() { left } else { buf.Len() }
        got := try input.Some(mut buf[..n])
        try self.Send(budget, w, buf[..got])
    }
}

Body.Inflate(
    mut self, io: Io, budget: mut Budget, src: mut Reader, w: mut Writer, z: mut compress.Inflater,
): Error!void {
    var buf: [Block]u8 = Zero()
    for {
        try Checkpoint(io)
        want := budget.Want(self.count, self.declared, buf.Len())
        n := z.Read(src, mut buf[..want]) else e {
            match e {
                ReadError { fail ReadError }
                OutOfMemory { fail OutOfMemory }
                compress.Truncated { fail Invalid(problem: Problem.Truncated) }
                _ { fail Invalid(problem: Problem.Header) }
            }
        }
        if n == 0 { break }
        try self.Send(budget, w, buf[..n])
    }
}

Body.Deflated(
    mut self, a: &Arena, io: Io, budget: mut Budget, input: mut Input, w: mut Writer,
): Error!void {
    var z := compress.Inflater.New(a)
    var empty: [1]u8 = [0]
    var r := (&Source).Reader(io, input, mut empty[..0])
    self.Inflate(io, budget, mut r, w, mut z) else e {
        if input.limited { fail Invalid(problem: Problem.Limits) }
        fail e
    }
    rest := z.Unused() else fail Invalid(problem: Problem.Truncated)
    try input.Unread(rest)
}

// A stored body has no end code. Require both equal lengths, a matching
// running CRC and a following ZIP header, even for the signed form.
// A coincidentally valid boundary can only cause a later directory check
// to reject the archive. It cannot silently change an accepted length.
Candidate(b: []u8, i: int, size: int): bool {
    if int(Word(b, i + 4)) != size || int(Word(b, i + 8)) != size { return false }
    sig := Word(b, i + 12)
    return sig == Local || sig == Central
}

Body.StreamStored(
    mut self,
    io: Io,
    budget: mut Budget,
    input: mut Input,
    w: mut Writer,
): Error!void {
    var buf: [Block]u8 = Zero()
    var keep := 0
    var bad_crc := false
    for {
        try Checkpoint(io)
        got := input.Some(mut buf[keep..]) else e {
            match e {
                Invalid(problem) {
                    if bad_crc && problem == Problem.Truncated { fail Invalid(problem: Problem.Checksum) }
                }
                _ {}
            }
            fail e
        }
        n := keep + got
        var i := 0
        var start := 0
        for n - i >= 20 {
            at := self.count + (i - start)
            signed := Word(&buf, i) == Descriptor && Candidate(&buf, i + 4, at)
            if signed || Candidate(&buf, i, at) {
                try self.Send(budget, w, buf[start..i])
                start = i
                k := if signed { i + 4 } else { i }
                if Word(&buf, k) == self.crc.Sum() {
                    try input.Unread(buf[k + 12..n])
                    return
                }
                // This may be ordinary payload. Keep looking for the real end.
                bad_crc = true
            }
            i += 1
        }
        if i > start { try self.Send(budget, w, buf[start..i]) }
        keep = n - i
        for j in 0..keep { buf[j] = buf[i + j] }
    }
}

ReadDescriptor(input: mut Input, crc: u32, compressed: int, size: int): Error!void {
    var d: [16]u8 = Zero()
    try input.Exact(mut d[..12])
    var k := 0
    if Word(&d, 0) == Descriptor {
        // An unsigned descriptor's CRC may itself equal the marker.
        if crc == Descriptor && int(Word(
            &d,
            4,
        )) == compressed && int(Word(&d, 8)) == size { return }
        try input.Exact(mut d[12..])
        k = 4
    }
    if Word(&d, k) != crc { fail Invalid(problem: Problem.Checksum) }
    if int(Word(&d, k + 4)) != compressed || int(Word(&d, k + 8)) != size {
        fail Invalid(problem: Problem.Size)
    }
}

CopyZip(
    a: &Arena, io: Io, budget: mut Budget, input: mut Input, w: mut Writer, body: mut Body, r: mut Record,
): Error!void {
    start := input.pos
    deferred := r.flags & HasDescriptor != 0
    if r.method == 0 && deferred {
        try body.StreamStored(io, budget, input, w)
        r.compressed = body.count
    } else {
        if r.method == 0 {
            try body.Stored(io, budget, input, w, r.size)
        } else {
            try body.Deflated(a, io, budget, input, w)
        }
        consumed := input.pos - start
        if deferred {
            try ReadDescriptor(input, body.crc.Sum(), consumed, body.count)
            r.compressed = consumed
        } else {
            if body.count != r.size || consumed != r.compressed { fail Invalid(problem: Problem.Size) }
            if body.crc.Sum() != r.crc { fail Invalid(problem: Problem.Checksum) }
        }
    }
    r.size = body.count
    r.crc = body.crc.Sum()
}
