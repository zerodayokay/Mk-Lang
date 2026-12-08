// Why: storage engines, network framing and Web APIs use CRC-32C (Castagnoli)
// checksums, which need bit-exact one-shot and incremental hashing at high
// throughput without unsafe code.
//
// What: Crc32c (one-shot) and Crc32cState (incremental), CRC-32C/Castagnoli
// (reflected polynomial 0x82F63B78, init and xorout 0xFFFFFFFF, check value
// 0xE3069283 for "123456789").
//
// How: compile-time slicing-by-16 tables in static .rodata (16 KiB, computed
// once by the evaluator), processing 16 bytes per iteration with four parallel
// word chains so the loop-carried dependency is minimal. Zero unsafe blocks.

const Crc32cPoly: u32 = 0x82F63B78
const Crc32cInitXor: u32 = 0xFFFFFFFF
const Crc32cByteMask: u32 = 0xFF
const Crc32cTableStride: int = 256
const Crc32cSliceTables: int = 16
const Crc32cTableEntries: int = Crc32cTableStride * Crc32cSliceTables
const Crc32cWideStep: int = 16
const Crc32cMidStep: int = 8

// Crc32cTables builds the sixteen 256-entry slicing-by-16 tables for the
// reflected Castagnoli polynomial at compile time.
Crc32cTables(): [Crc32cTableEntries]u32 {
    var t: [Crc32cTableEntries]u32 = [0; Crc32cTableEntries]
    for i in 0..Crc32cTableStride {
        var c: u32 = Trunc[u32](i)
        for _ in 0..8 {
            c = if c & 1 != 0 { (c >> 1) ^ Crc32cPoly } else { c >> 1 }
        }
        t[i] = c
    }
    for i in 0..Crc32cTableStride {
        var c := t[i]
        for k in 1..Crc32cSliceTables {
            c = t[int(c & Crc32cByteMask)] ^ (c >> 8)
            t[k * Crc32cTableStride + i] = c
        }
    }
    return t
}

// Crc32c16 holds the 16 slicing-by-16 tables in static read-only data (16 KiB).
const Crc32c16: [Crc32cTableEntries]u32 = Crc32cTables()

/// Returns the CRC-32C (Castagnoli) checksum of data (reflected polynomial
/// 0x82F63B78, check value 0xE3069283 for "123456789"). Cannot fail. O(n);
/// allocates nothing.
export Crc32c(data: []u8): u32 {
    return Crc32cUpdate(Crc32cInitXor, data) ^ Crc32cInitXor
}

/// Crc32cState is an incremental CRC-32C (Castagnoli) checksum. Its zero value
/// is the checksum of the empty message, so the type is zero-valid.
export struct Crc32cState {
    crc: u32
}

/// Returns the state of the empty message. O(1); allocates nothing.
export Crc32cState.New(): Crc32cState {
    return Crc32cState(crc: 0)
}

/// Absorbs data. Any split of bytes yields the same checksum as Crc32c of the
/// concatenation. O(data.Len()); allocates nothing and copies nothing.
export Crc32cState.Bytes(mut self, data: []u8) {
    self.crc = Crc32cUpdate(self.crc ^ Crc32cInitXor, data) ^ Crc32cInitXor
}

/// Returns the CRC-32C of everything absorbed; the state can keep absorbing.
/// O(1); allocates nothing.
export Crc32cState.Sum(self): u32 {
    return self.crc
}

// Crc32cUpdate runs the pre-inverted CRC-32C register over data using
// slicing-by-16, then an 8-byte step and a byte-at-a-time tail.
Crc32cUpdate(crc: u32, data: []u8): u32 {
    t := &Crc32c16
    var c := crc
    var i := 0
    n := data.Len()
    for n - i >= Crc32cWideStep {
        w := data[i..n][0..Crc32cWideStep]
        a := c ^ Le32(w, 0)
        b := Le32(w, 4)
        d := Le32(w, 8)
        e := Le32(w, 12)
        c = t[11 * Crc32cTableStride + int(b & Crc32cByteMask)] ^
            t[10 * Crc32cTableStride + int((b >> 8) & Crc32cByteMask)] ^
            t[9 * Crc32cTableStride + int((b >> 16) & Crc32cByteMask)] ^
            t[8 * Crc32cTableStride + int(b >> 24)] ^
            t[7 * Crc32cTableStride + int(d & Crc32cByteMask)] ^
            t[6 * Crc32cTableStride + int((d >> 8) & Crc32cByteMask)] ^
            t[5 * Crc32cTableStride + int((d >> 16) & Crc32cByteMask)] ^
            t[4 * Crc32cTableStride + int(d >> 24)] ^
            t[3 * Crc32cTableStride + int(e & Crc32cByteMask)] ^
            t[2 * Crc32cTableStride + int((e >> 8) & Crc32cByteMask)] ^
            t[Crc32cTableStride + int((e >> 16) & Crc32cByteMask)] ^
            t[int(e >> 24)] ^
            t[15 * Crc32cTableStride + int(a & Crc32cByteMask)] ^
            t[14 * Crc32cTableStride + int((a >> 8) & Crc32cByteMask)] ^
            t[13 * Crc32cTableStride + int((a >> 16) & Crc32cByteMask)] ^
            t[12 * Crc32cTableStride + int(a >> 24)]
        i += Crc32cWideStep
    }
    if n - i >= Crc32cMidStep {
        w := data[i..n][0..Crc32cMidStep]
        a := c ^ Le32(w, 0)
        b := Le32(w, 4)
        c = t[3 * Crc32cTableStride + int(b & Crc32cByteMask)] ^
            t[2 * Crc32cTableStride + int((b >> 8) & Crc32cByteMask)] ^
            t[Crc32cTableStride + int((b >> 16) & Crc32cByteMask)] ^
            t[int(b >> 24)] ^
            t[7 * Crc32cTableStride + int(a & Crc32cByteMask)] ^
            t[6 * Crc32cTableStride + int((a >> 8) & Crc32cByteMask)] ^
            t[5 * Crc32cTableStride + int((a >> 16) & Crc32cByteMask)] ^
            t[4 * Crc32cTableStride + int(a >> 24)]
        i += Crc32cMidStep
    }
    for i < n {
        c = t[int((c ^ u32(data[i])) & Crc32cByteMask)] ^ (c >> 8)
        i += 1
    }
    return c
}
