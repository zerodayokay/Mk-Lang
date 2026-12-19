// Why: a ZIP data descriptor can arrive in the same read as the last
// compressed block. A stream need not support seeks in either direction.
// What: bounded input, including unread bytes, and counted output.
// How: an input serves the suffix before it calls its source again. The
// logical offset always points to the next byte the parser will consume.

import std.text

view struct Input {
    src: mut Reader
    tail: mut []u8
    start: int
    pos: int
    limit: int
    limited: bool
}

Input.Read(mut self, dst: mut []u8): ReadError!int {
    if dst.Len() == 0 { return 0 }
    left := self.limit - self.pos
    if left == 0 {
        self.limited = true
        fail ReadError
    }
    want := if left < dst.Len() { left } else { dst.Len() }
    ready := self.tail.Len() - self.start
    if ready > 0 {
        n := if want < ready { want } else { ready }
        (mut dst[..n]).CopyFrom(self.tail[self.start..self.start + n])
        self.start += n
        self.pos += n
        return n
    }
    n := try self.src.Read(mut dst[..want])
    self.pos += n
    return n
}

Input.Some(mut self, dst: mut []u8): Invalid|ReadError!int {
    n := self.Read(dst) else {
        if self.limited { fail Invalid(problem: Problem.Limits) }
        fail ReadError
    }
    if n == 0 { fail Invalid(problem: Problem.Truncated) }
    return n
}

Input.Exact(mut self, dst: mut []u8): Invalid|ReadError!void {
    var next := 0
    for next < dst.Len() {
        next += try self.Some(mut dst[next..])
    }
}

Input.Skip(mut self, count: int): Invalid|ReadError!void {
    var left := count
    var buf: [4096]u8 = Zero()
    for left > 0 {
        n := if left < buf.Len() { left } else { buf.Len() }
        try self.Exact(mut buf[..n])
        left -= n
    }
}

// A successful probe establishes EOF. A rejection consumes at most one
// extra byte if the stream is longer than the wire budget.
Input.End(mut self): Invalid|ReadError!void {
    var b: [1]u8 = [0]
    if self.start != self.tail.Len() || try self.src.Read(mut b) != 0 {
        if self.pos >= self.limit { fail Invalid(problem: Problem.Limits) }
        fail Invalid(problem: Problem.Header)
    }
}

Input.Unread(mut self, src: []u8): Invalid!void {
    if src.Len() > self.start || src.Len() > self.pos { fail Invalid(problem: Problem.Size) }
    old := self.start
    self.start -= src.Len()
    self.pos -= src.Len()
    (mut self.tail[self.start..old]).CopyFrom(src)
}

Fill(s: mut Input, io: Io, dst: mut []u8): ReadError!int {
    return try s.Read(dst)
}

const Source = text.Source[Input].New(Fill)

struct Position {
    pos: int
    limit: int
    limited: bool
    failed: bool
}

view struct Output {
    dst: mut Writer
    cursor: mut Position
}

Output.Send(mut self, bytes: []u8): Invalid|WriteError!void {
    if bytes.Len() > self.cursor.limit - self.cursor.pos {
        self.cursor.limited = true
        fail Invalid(problem: Problem.Limits)
    }
    try self.dst.Bytes(bytes)
    self.cursor.pos += bytes.Len()
}

SendCompressed(s: mut Output, bytes: []u8): WriteError!void {
    s.Send(bytes) else fail WriteError
}

const Sink = text.Sink[Output].New(SendCompressed)
