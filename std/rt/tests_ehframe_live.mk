// Why: the .eh_frame registry is read lock-free by fault handlers and panic
// walks while other threads register, re-register and unregister tables
// whose bytes the caller unmaps as soon as unregistration returns.
//
// What: the RT-EhLive-* blocks: a table registered twice for the same region
// and start stays found and takes the new length, unregistration after that
// removes it, and a reader scanning a large table while its region is
// unregistered and unmapped never reads the unmapped bytes.
//
// How: CIE/FDE tables are written into committed sys.Reserve pages and
// looked up through HasFdeAt; the concurrent block runs a reader thread that
// scans without pause while the test thread cycles a 64 KiB table through
// register, unregister and sys.Release.

import std.core
import std.raw
import std.sys

const EhLiveCieBytes: [24]u8 = [
    20,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    1,
    122,
    82,
    0,
    1,
    0x78,
    16,
    1,
    0x1B,
    0x0C,
    7,
    8,
    0x90,
    1,
    0,
    0,
]

// EhLiveCie writes a 24-byte zR CIE at base (pcrel|sdata4 FDE pointers,
// DW_CFA_def_cfa rsp+8, DW_CFA_offset rip,-8) and returns its size.
EhLiveCie(base: uint): uint {
    unsafe "base..base+24 lies inside a committed table page the caller owns" {
        b := raw.FromAddr[u8](base)
        for i in 0..24 {
            raw.Write(raw.Offset(b, i), EhLiveCieBytes[i])
        }
    }
    return 24
}

// EhLiveFde writes a 28-byte FDE at p whose CIE is at cie and which covers
// [code, code + 0x30), and returns its size; code - p must fit in an i32.
EhLiveFde(p: uint, cie: uint, code: uint): uint {
    unsafe "p..p+28 lies inside a committed table page the caller owns" {
        raw.WriteUnaligned(raw.FromAddr[u32](p), 24)
        raw.WriteUnaligned(raw.FromAddr[u32](p + 4), Trunc[u32](p + 4 - cie))
        raw.WriteUnaligned(
            raw.FromAddr[i32](p + 8),
            Trunc[i32](Trunc[i64](code) - Trunc[i64](p + 8)),
        )
        raw.WriteUnaligned(raw.FromAddr[u32](p + 12), 0x30)
        for i in 16..28 {
            raw.Write(raw.FromAddr[u8](p + Trunc[uint](i)), 0)
        }
    }
    return 28
}

// EhLivePages reserves and commits size bytes for a table.
EhLivePages(size: int): uint {
    p := sys.Reserve(size, sys.PageSize())
    Assert(!raw.IsNull(p))
    Assert(sys.Commit(p, size))
    return raw.Addr(p)
}

// EhLiveFree releases EhLivePages' size bytes at base.
EhLiveFree(base: uint, size: int) {
    unsafe "base is EhLivePages' reservation of size bytes, released once" {
        sys.Release(raw.FromAddr[u8](base), size)
    }
}

test "RT-EhLive-Reregister a table registered again stays found and takes the new length" {
    base := EhLivePages(4096)
    code := base + 0x10_0000
    cie := EhLiveCie(base)
    fde := EhLiveFde(base + cie, base, code)
    total := Trunc[int](cie + fde) + 4
    Assert(EhRegister(base, base, total))
    Assert(HasFdeAt(code + 0x10))
    // The same region and start again with the same length: still live.
    Assert(EhRegister(base, base, total))
    Assert(HasFdeAt(code + 0x10))
    Assert(HasFdeAt(code))
    Assert(!HasFdeAt(code + 0x30))
    // Again over the CIE alone: the FDE is now outside the table.
    Assert(EhRegister(base, base, Trunc[int](cie)))
    Assert(!HasFdeAt(code + 0x10))
    // And again with the full length: found once more.
    Assert(EhRegister(base, base, total))
    Assert(HasFdeAt(code + 0x10))
    // A second region's table registered beside it is found too.
    other := EhLivePages(4096)
    ocode := other + 0x10_0000
    ocie := EhLiveCie(other)
    ofde := EhLiveFde(other + ocie, other, ocode)
    Assert(EhRegister(other, other, Trunc[int](ocie + ofde) + 4))
    Assert(HasFdeAt(ocode + 4))
    Assert(HasFdeAt(code + 4))
    // Unregistering the first region removes its table and leaves the other.
    EhUnregisterImpl(base)
    Assert(!HasFdeAt(code + 0x10))
    Assert(HasFdeAt(ocode + 4))
    EhUnregisterImpl(other)
    Assert(!HasFdeAt(ocode + 4))
    EhLiveFree(base, 4096)
    EhLiveFree(other, 4096)
}

// The concurrent block's reader: EhLiveStop ends it, EhLiveScans counts its
// finished lookups, EhLiveDone is set when it has returned.
var EhLiveStop: raw.Atomic[u32] = raw.Atomic[u32].New(0)
var EhLiveScans: raw.Atomic[u64] = raw.Atomic[u64].New(0)
var EhLiveDone: raw.Atomic[u32] = raw.Atomic[u32].New(0)

const EhLiveBytes: int = 65536
const EhLiveMiss: uint = 16

// EhLiveReader looks up a pc no FDE covers, so every lookup reads every
// registered table to its end.
EhLiveReader(p: *u8) {
    for EhLiveStop.Load() == 0 {
        Assert(!HasFdeAt(EhLiveMiss))
        _ = EhLiveScans.Add(1)
    }
    EhLiveDone.Store(1)
}

// EhLiveStart starts EhLiveReader's thread (a test block's sys names its
// System, so the module is reached from here).
EhLiveStart() {
    unsafe "the thread reads only globals and the registry" {
        Assert(sys.ThreadStart(EhLiveReader, raw.Null[u8](), 1 << 20).err == core.SysErr.None)
    }
}

// EhLiveCycle registers a 64 KiB table of FDEs that miss EhLiveMiss, waits
// until the reader has finished two lookups since, so it is inside one that
// reads this table, then unregisters it and unmaps its pages.
EhLiveCycle() {
    base := EhLivePages(EhLiveBytes)
    cie := EhLiveCie(base)
    var p := base + cie
    var code := base + 0x10_0000
    for p + 28 + 4 <= base + Trunc[uint](EhLiveBytes) {
        p += EhLiveFde(p, base, code)
        code += 0x40
    }
    len := Trunc[int](p - base) + 4
    Assert(EhRegister(base, base, len))
    s0 := EhLiveScans.Load()
    for EhLiveScans.Load() < s0 + 2 {
        sys.ThreadYield()
    }
    EhUnregisterImpl(base)
    EhLiveFree(base, EhLiveBytes)
}

// EhLiveFinish stops the reader and waits until it has returned.
EhLiveFinish() {
    EhLiveStop.Store(1)
    for EhLiveDone.Load() == 0 {
        sys.ThreadYield()
    }
    Assert(EhLiveScans.Load() >= 400)
}

test "RT-EhLive-Unmap a table unregistered and unmapped under a running lookup is never read" {
    EhLiveStart()
    for _ in 0..200 {
        EhLiveCycle()
    }
    EhLiveFinish()
}
