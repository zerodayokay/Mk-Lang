// Why: configuration can change while being read. A size check at open
// cannot enforce a byte limit or handle input with no recorded size.
//
// What: Read loads a single TOML file through the caller's Io.
//
// How: read at most one byte over the configured limit. Close on success
// and abandon the handle on any earlier error. Parse only complete UTF-8.

import std.fs
import toml

/// Read and parse one file into a. No environment or flags are consulted.
/// The arena retains the bounded input buffer and parsed values. An error
/// leaves the arena available for the caller to reset.
export Read(
    a: &Arena,
    io: Io,
    path: str,
    limits: toml.Limits,
): fs.Error|toml.Error!toml.Value from a {
    try limits.Validate()
    var bytes := List[u8].New(a)
    var buf: [4096]u8 = Zero()
    var file := try fs.Open(io, path)
    onerr file.Abandon()
    for {
        left := limits.bytes - bytes.Len()
        want := if left >= buf.Len() { buf.Len() } else { left + 1 }
        n := try file.Read(io, mut buf[..want])
        if n == 0 { break }
        if n > left {
            try bytes.Extend(buf[..left])
            p := toml.Position.After(bytes.Items())
            fail toml.Invalid(
                problem: toml.Problem.TooLarge,
                offset: p.offset,
                line: p.line,
                column: p.column,
            )
        }
        try bytes.Extend(buf[..n])
    }
    try file.Close(io)
    text := try str.From(bytes.Done()[..])
    return try toml.Parse(a, text, limits)
}
