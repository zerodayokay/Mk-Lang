// Why: parsers accept a Reader, but generated and transformed data may
// arrive incrementally without a file, socket or complete byte slice.
// What: Source, a typed callback adapter for building Readers.
// How: reuse the same exclusive-state port as the standard library. The
// resulting Reader holds the port, state and buffer for the whole loan.

import std.core

/// Makes a Reader over caller-owned state S. Pass a function with signature
/// `(mut S, Io, mut []u8): ReadError!int` to `Source[S].New`. It must write
/// and return up to the destination length, return zero at EOF, and avoid
/// consuming input on ReadError. `Reader(io, state, buf)` holds the state
/// exclusively and buffers reads in buf. An empty buf makes each Read
/// call the callback directly. In that mode, interrupted Line and Until
/// calls lose their prefix. Construction takes O(1) and allocates nothing.
export type Source[S] = core.ReadPortMut[S]
