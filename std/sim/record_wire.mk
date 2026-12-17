// Why: the Recorder and Replayer share deterministic input hashing and
// fixed-layout little-endian wire encoding for tape records, addresses, and
// stat metadata.
//
// What: FnvSeed, FnvPrime, FnvBytes, Digest, FnvU64, FnvI, FnvAddr, PutU64,
// GetU64, AddrSize, StatSize, PutAddr, GetAddr, PutStat, and GetStat.
//
// How: uses FNV-1a for fixed-size fields, std.hash.Xx64 for bulk payloads, and
// explicit little-endian byte packing for wire portability.

import std.core
import std.hash

// ---------------------------------------------------------------------------
// The digest.

const FnvSeed: u64 = 0xCBF29CE484222325
const FnvPrime: u64 = 0x100000001B3

FnvBytes(d: u64, b: []u8): u64 {
    var h := d
    for i in 0..b.Len() {
        h = (h ^ u64(b[i])) *% FnvPrime
    }
    return h
}

// Digest is the recorder's digest of a call's bulk input (written and
// sent bytes): XXH64 seeded by the digest so far (std.hash's
// Xx64, about an order of magnitude faster than a byte-at-a-time FNV-1a,
// whose serial multiply chain bounds it near 1 GB/s). FNV-1a stays for the
// few fixed-size fields (FnvU64, FnvI).
Digest(d: u64, b: []u8): u64 {
    return hash.Xx64(b, d)
}

FnvU64(d: u64, x: u64): u64 {
    var h := d
    for k in 0..8 {
        h = (h ^ ((x >> Trunc[u64](k * 8)) & 0xFF)) *% FnvPrime
    }
    return h
}

FnvI(d: u64, x: i64): u64 {
    return FnvU64(d, Trunc[u64](x))
}

FnvAddr(d: u64, a: core.IoAddr): u64 {
    var h := FnvBytes(d, &a.ip)
    h = FnvU64(h, u64(a.port))
    if a.v6 {
        h = FnvU64(h, 1)
    }
    return FnvU64(h, u64(a.zone))
}

// ---------------------------------------------------------------------------
// Encoding.

PutU64(v: mut Vec[u8], x: u64): bool {
    var b: [8]u8 = [0; 8]
    for k in 0..8 {
        b[k] = Trunc[u8](x >> Trunc[u64](k * 8))
    }
    return AppendBytes(v, &b)
}

GetU64(b: []u8, at: int): u64 {
    var x: u64 = 0
    for k in 0..8 {
        x = x | (u64(b[at + k]) << Trunc[u64](k * 8))
    }
    return x
}

// AddrBytes and StatBytes are the payload layouts of an IoAddr (23 bytes)
// and an IoStat (20 bytes).
const AddrSize: int = 23
const StatSize: int = 20

PutAddr(out: mut []u8, at: int, a: core.IoAddr) {
    for k in 0..16 {
        out[at + k] = a.ip[k]
    }
    out[at + 16] = Trunc[u8](a.port)
    out[at + 17] = Trunc[u8](a.port >> 8)
    var v6: u8 = 0
    if a.v6 {
        v6 = 1
    }
    out[at + 18] = v6
    for k in 0..4 {
        out[at + 19 + k] = Trunc[u8](a.zone >> Trunc[u32](k * 8))
    }
}

GetAddr(b: []u8, at: int): core.IoAddr {
    var ip: [16]u8 = [0; 16]
    for k in 0..16 {
        ip[k] = b[at + k]
    }
    var zone: u32 = 0
    for k in 0..4 {
        zone = zone | (u32(b[at + 19 + k]) << Trunc[u32](k * 8))
    }
    return core.IoAddr(
        ip,
        port: u16(b[at + 16]) | (u16(b[at + 17]) << 8),
        v6: b[at + 18] == 1,
        zone,
    )
}

PutStat(out: mut []u8, at: int, s: core.IoStat) {
    for k in 0..4 {
        out[at + k] = Trunc[u8](s.kind >> Trunc[u32](k * 8))
    }
    for k in 0..8 {
        out[at + 4 + k] = Trunc[u8](Trunc[u64](s.size) >> Trunc[u64](k * 8))
        out[at + 12 + k] = Trunc[u8](Trunc[u64](s.modified) >> Trunc[u64](k * 8))
    }
}

GetStat(b: []u8, at: int): core.IoStat {
    var kind: u32 = 0
    for k in 0..4 {
        kind = kind | (u32(b[at + k]) << Trunc[u32](k * 8))
    }
    return core.IoStat(
        kind,
        size: Trunc[i64](GetU64(b, at + 4)),
        modified: Trunc[i64](GetU64(b, at + 12)),
    )
}
