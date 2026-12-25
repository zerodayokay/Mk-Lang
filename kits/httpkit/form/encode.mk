// Why: an HTTP client can send a known length without joining the form
// into a second contiguous buffer.
// What: validated size calculation and streaming output from borrowed parts.
// How: count headers using the same formatter as the writer, validate all
// limits and delimiter positions, then send bounded chunks in order.

import std.text

/// A borrowed field or file for writing. Repeating a name is allowed.
export struct Part {
    export header: Header
    export data: []u8
}

Header.Emit(&self, w: mut Writer): WriteError!void {
    try {
        w.Str("Content-Disposition: form-data; name=\"")
        w.Str(self.name)
        w.Str("\"")
    }
    if file := self.filename {
        try {
            w.Str("; filename=\"")
            w.Str(file)
            w.Str("\"")
        }
    }
    try w.Str("\r\n")
    if kind := self.content_type {
        try {
            w.Str("Content-Type: ")
            w.Str(kind)
            w.Str("\r\n")
        }
    }
    try w.Str("\r\n")
}

Header.Length(&self): int {
    var bytes: [1]u8 = [0]
    var count := text.Capped.New(mut bytes[..0])
    var w := count.Writer()
    self.Emit(mut w).Must()
    return count.Dropped()
}

// A boundary cannot be a line prefix inside a part. Match bytes without
// interpreting the payload as text. Bound the work between checkpoints.
CheckData(io: Io, data: []u8, boundary: str): Invalid|Canceled!void {
    for i, c in data {
        if i % 8192 == 0 { try Checkpoint(io) }
        if c != b'-' || data.Len() - i < boundary.Len() + 2 || data[i + 1] != b'-' { continue }
        if i != 0 && (i < 2 || data[i - 2] != 13 || data[i - 1] != 10) { continue }
        var same := true
        for j, b in boundary.AsBytes() {
            if data[i + 2 + j] != b {
                same = false
                break
            }
        }
        if same { fail Invalid(problem: .Boundary) }
    }
}

/// Validate the metadata, payload limits and delimiter, including boundary
/// collisions. Return the exact number of wire bytes with the closing CRLF.
/// O(input bytes) for a fixed boundary, constant space, no allocation or
/// output. Check cancellation at each part and during large payload scans.
export Size(io: Io, boundary: str, parts: []Part, limits: Limits): Canceled|Invalid!int {
    try {
        limits.Check()
        CheckBoundary(boundary)
        Checkpoint(io)
    }
    var size := boundary.Len() + 6
    var total := 0
    if size > limits.wire || parts.Len() > limits.parts { fail Invalid(problem: .Limit) }
    for part in parts {
        try Checkpoint(io)
        try part.header.Check(limits.headers)
        n := part.header.Length()
        count := part.data.Len()
        if n > limits.headers || count > limits.part || count > limits.total - total {
            fail Invalid(problem: .Limit)
        }
        // Opening delimiter, metadata, trailing CRLF.
        overhead := boundary.Len() + 6 + n
        if overhead > limits.wire - size || count > limits.wire - size - overhead {
            fail Invalid(problem: .Limit)
        }
        try CheckData(io, part.data, boundary)
        size += overhead + count
        total += count
    }
    return size
}

/// Validate as Size does before sending any bytes. Write each part in
/// order, then the closing delimiter. The caller flushes w. Cancellation
/// or a writer failure can leave partial output. Return the byte count.
/// O(input bytes) for a fixed boundary. No allocation or retained input.
export Write(
    io: Io, w: mut Writer, boundary: str, parts: []Part, limits: Limits,
): Canceled|Invalid|WriteError!int {
    n := try Size(io, boundary, parts, limits)
    for part in parts {
        try {
            Checkpoint(io)
            w.Str("--")
            w.Str(boundary)
            w.Str("\r\n")
            part.header.Emit(w)
        }
        var offset := 0
        for offset < part.data.Len() {
            try Checkpoint(io)
            left := part.data.Len() - offset
            k := if left < 8192 { left } else { 8192 }
            try w.Bytes(part.data[offset..offset + k])
            offset += k
        }
        try w.Str("\r\n")
    }
    try {
        Checkpoint(io)
        w.Str("--")
        w.Str(boundary)
        w.Str("--\r\n")
    }
    return n
}
