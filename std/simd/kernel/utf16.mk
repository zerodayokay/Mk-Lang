// Why: UTF-8 to UTF-16 conversion needs a shared masked vector step.
//
// What: Utf8To16Step re-exported from std.simd.
//
// How: thin forwarding wrapper over std.simd.Utf8To16Step so the lookup tables
// live once in std.simd.

import std.simd

/// The step over v, sixteen bytes from the start of a scalar.
export Utf8To16Step(v: simd.Vec[u8, 16]): (read: int, wrote: int, units: simd.Vec[u16, 8]) {
    return simd.Utf8To16Step(v)
}
