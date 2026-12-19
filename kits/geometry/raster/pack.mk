// Why: an incomplete GPU uniform is difficult to diagnose after upload.
// What: checked little-endian stores for complete vectors and matrices.
// How: preflight the entire destination span, then use std.binary to
// write the IEEE encodings. Offsets need no alignment.

import std.binary

Check(length: int, at: int, needed: int): binary.Bounds!void {
    if at < 0 || at > length {
        fail binary.Bounds(offset: at, needed, remaining: 0)
    }
    if needed > length - at {
        fail binary.Bounds(offset: at, needed, remaining: length - at)
    }
}

/// Writes 16 bytes in x, y, z, w order. Bounds leaves dst unchanged.
/// O(1), no allocation.
export noalloc Vec4.Put(self, dst: mut []u8, at: int): binary.Bounds!void {
    try Check(dst.Len(), at, 16)
    try binary.Little.PutU32(dst, at, self.x.Bits())
    try binary.Little.PutU32(dst, at + 4, self.y.Bits())
    try binary.Little.PutU32(dst, at + 8, self.z.Bits())
    try binary.Little.PutU32(dst, at + 12, self.w.Bits())
}

/// Writes all four rows, 64 bytes without padding. Bounds leaves dst
/// unchanged. O(1), no allocation.
export noalloc Mat4.Put(&self, dst: mut []u8, at: int): binary.Bounds!void {
    try Check(dst.Len(), at, 64)
    for i in 0..16 {
        try binary.Little.PutU32(dst, at + i * 4, self.m[i].Bits())
    }
}
