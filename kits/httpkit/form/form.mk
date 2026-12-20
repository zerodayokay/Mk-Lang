// Why: HTTP form fields may repeat and a file can contain arbitrary bytes.
// What: bounded multipart/form-data metadata and field syntax.
// How: use plain strings for names, leave file names as metadata and
// constrain both the representation and its individual pieces.

import syntax
import std.ascii
import std.time

/// The cause of a rejected form. State reports a call out of order.
export enum Problem {
    Boundary
    Header
    Limit
    Truncated
    Trailing
    State
}

/// A format, budget or sequencing error. No field contents are retained.
export error Invalid(problem: Problem)

/// Byte limits and part count. Zero is a real limit. Count headers through
/// the blank line, bodies without their delimiters and wire bytes in full.
export struct Limits {
    export parts: int
    export headers: int
    export part: int
    export total: int
    export wire: int
}

/// 128 parts, 8 KiB of header bytes per part, 8 MiB per body,
/// 16 MiB across bodies and 18 MiB for the complete message.
export Limits.Default(): Limits {
    return Limits(parts: 128, headers: 8192, part: 8388608, total: 16777216, wire: 18874368)
}

/// Metadata of a single form-data part. Never use a client-supplied
/// filename directly as a local path. Absent and empty filenames differ.
export struct Header {
    export name: str
    export filename: ?str
    export content_type: ?str
}

Limits.Check(&self): Invalid!void {
    if self.parts < 0 || self.headers < 0 || self.headers > 65536 ||
        self.part < 0 || self.total < 0 || self.wire < 0 {
        fail Invalid(problem: Problem.Limit)
    }
}

Checkpoint(io: Io): Canceled!void {
    try io.Sleep(time.Millis(0))
}

CheckBoundary(boundary: str): Invalid!void {
    if boundary.Len() == 0 || boundary.Len() > 70 || boundary.EndsWith(" ") {
        fail Invalid(problem: Problem.Boundary)
    }
    for c in boundary.AsBytes() {
        if ascii.IsAlpha(c) || ascii.IsDigit(c) { continue }
        match c {
            b'\'' | b'(' | b')' | b'+' | b'_' | b',' | b'-' | b'.' | b'/' |
                b':' | b'=' | b'?' | b' ' {}
            _ { fail Invalid(problem: Problem.Boundary) }
        }
    }
}

// Restrict quoted parameters to text that round trips without escapes.
QuotedText(s: str): bool {
    for c in s.AsBytes() {
        if c < 32 || c == 127 || c == b'"' || c == b'\\' { return false }
    }
    return true
}

// A part's media type can itself have quoted parameters.
Media(s: str): bool {
    if s.Len() == 0 || syntax.TrimOWS(s) != s { return false }
    for b in s.AsBytes() {
        if b < 32 || b > 126 { return false }
    }
    return true
}

Header.Check(&self, max: int): Invalid!void {
    if self.name.Len() > max { fail Invalid(problem: Problem.Limit) }
    if self.name == "" || !QuotedText(self.name) { fail Invalid(problem: Problem.Header) }
    if file := self.filename {
        if file.Len() > max { fail Invalid(problem: Problem.Limit) }
        if !QuotedText(file) { fail Invalid(problem: Problem.Header) }
    }
    if kind := self.content_type {
        if kind.Len() > max { fail Invalid(problem: Problem.Limit) }
        if !Media(kind) { fail Invalid(problem: Problem.Header) }
    }
}
