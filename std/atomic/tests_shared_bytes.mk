// Why: atomic.SharedBytes must perform exact-width, tear-free, mixed-width
// atomic and unordered operations across all four widths and concurrent tasks.
//
// What: unit and multi-task stress tests for SharedBytes (FromMut, FromAtomic,
// Sub, Load/Store across orders, Swap, FetchAdd/Sub/And/Or/Xor, CompareExchange,
// Copy up/down, Fill, and mixed-width concurrent consistency).
//
// How: run by `mk test --std=std.atomic -run "SharedBytes "` from
// std/std-shared_bytes_test.go (dev, release, --backend=native, 1 & 8 carriers).

align(8) struct SbBuf256 {
    bytes: [256]u8
}

align(8) struct SbAtomic24 {
    bytes: [24]Atomic[u8]
}

NewSbAtomic24(): SbAtomic24 {
    return SbAtomic24(bytes: [
        Atomic[u8].New(0), Atomic[u8].New(0), Atomic[u8].New(0), Atomic[u8].New(0),
        Atomic[u8].New(0), Atomic[u8].New(0), Atomic[u8].New(0), Atomic[u8].New(0),
        Atomic[u8].New(0), Atomic[u8].New(0), Atomic[u8].New(0), Atomic[u8].New(0),
        Atomic[u8].New(0), Atomic[u8].New(0), Atomic[u8].New(0), Atomic[u8].New(0),
        Atomic[u8].New(0), Atomic[u8].New(0), Atomic[u8].New(0), Atomic[u8].New(0),
        Atomic[u8].New(0), Atomic[u8].New(0), Atomic[u8].New(0), Atomic[u8].New(0),
    ])
}

SbUntouched(sb: &SharedBytes, off: int, width: int): bool {
    return sb.Load8(off - 1, Unordered) == 0xA5 && sb.Load8(off + width, Unordered) == 0xA5
}

test "SharedBytes single-element ops at 1, 2, 4, and 8 byte widths" {
    var holder := SbBuf256(bytes: [0xA5; 256])
    sb := SharedBytes.FromMut(mut holder.bytes)
    Assert(sb.Len() == 256)

    // 1-byte
    o8 := 17
    sb.Store8(o8, 0x7F, Unordered)
    Assert(sb.Load8(
        o8,
        Unordered,
    ) == 0x7F && sb.Load8(
        o8,
        Relaxed,
    ) == 0x7F && sb.Load8(o8, Acquire) == 0x7F && sb.Load8(o8, SeqCst) == 0x7F)
    sb.Store8(o8, 0xFE, SeqCst)
    Assert(sb.FetchAdd8(o8, 3) == 0xFE && sb.Load8(o8, Unordered) == 0x01)
    Assert(sb.FetchSub8(o8, 2) == 0x01 && sb.Load8(o8, Unordered) == 0xFF)
    Assert(sb.FetchAnd8(o8, 0x0F) == 0xFF && sb.Load8(o8, Unordered) == 0x0F)
    Assert(sb.FetchOr8(o8, 0x80) == 0x0F && sb.Load8(o8, Unordered) == 0x8F)
    Assert(sb.FetchXor8(o8, 0xFF) == 0x8F && sb.Load8(o8, Unordered) == 0x70)
    Assert(sb.Swap8(o8, 0x11) == 0x70)
    c8a := sb.CompareExchange8(o8, 0x22, 0x33)
    Assert(!c8a.ok && c8a.value == 0x11 && sb.Load8(o8, Unordered) == 0x11)
    c8b := sb.CompareExchange8(o8, 0x11, 0x33)
    Assert(c8b.ok && c8b.value == 0x11 && sb.Load8(o8, Unordered) == 0x33)
    Assert(SbUntouched(&sb, o8, 1))

    // 2-byte
    o16 := 34
    sb.Store16(o16, 0xFFFF, Release)
    Assert(sb.Load16(o16, Unordered) == 0xFFFF && sb.Load16(o16, SeqCst) == 0xFFFF)
    Assert(sb.FetchAdd16(o16, 2) == 0xFFFF && sb.Load16(o16, Unordered) == 1)
    Assert(sb.FetchSub16(o16, 2) == 1 && sb.Load16(o16, Unordered) == 0xFFFF)
    Assert(sb.FetchAnd16(o16, 0x00F0) == 0xFFFF && sb.Load16(o16, Unordered) == 0x00F0)
    Assert(sb.FetchOr16(o16, 0x8000) == 0x00F0 && sb.Load16(o16, Unordered) == 0x80F0)
    Assert(sb.FetchXor16(o16, 0x80FF) == 0x80F0 && sb.Load16(o16, Unordered) == 0x000F)
    sb.Store16(o16, 0x1234, SeqCst)
    Assert(sb.Swap16(o16, 0xBEEF) == 0x1234)
    c16a := sb.CompareExchange16(o16, 0, 1)
    Assert(!c16a.ok && c16a.value == 0xBEEF)
    c16b := sb.CompareExchange16(o16, 0xBEEF, 1)
    Assert(c16b.ok && c16b.value == 0xBEEF && sb.Load16(o16, Unordered) == 1)
    Assert(SbUntouched(&sb, o16, 2))

    // 4-byte
    o32 := 68
    sb.Store32(o32, 0xFFFF_FFFF, Relaxed)
    Assert(sb.Load32(o32, Unordered) == 0xFFFF_FFFF && sb.Load32(o32, Acquire) == 0xFFFF_FFFF)
    Assert(sb.FetchAdd32(o32, 1) == 0xFFFF_FFFF && sb.Load32(o32, Unordered) == 0)
    Assert(sb.FetchSub32(o32, 1) == 0 && sb.Load32(o32, Unordered) == 0xFFFF_FFFF)
    Assert(sb.FetchAnd32(
        o32,
        0x0000_FF00,
    ) == 0xFFFF_FFFF && sb.Load32(o32, Unordered) == 0x0000_FF00)
    Assert(sb.FetchOr32(
        o32,
        0x8000_0000,
    ) == 0x0000_FF00 && sb.Load32(o32, Unordered) == 0x8000_FF00)
    Assert(sb.FetchXor32(
        o32,
        0x8000_0001,
    ) == 0x8000_FF00 && sb.Load32(o32, Unordered) == 0x0000_FF01)
    sb.Store32(o32, 7, SeqCst)
    Assert(sb.Swap32(o32, 9) == 7)
    c32a := sb.CompareExchange32(o32, 7, 1)
    Assert(!c32a.ok && c32a.value == 9)
    c32b := sb.CompareExchange32(o32, 9, 1)
    Assert(c32b.ok && c32b.value == 9 && sb.Load32(o32, Unordered) == 1)
    Assert(SbUntouched(&sb, o32, 4))

    // 8-byte
    o64 := 136
    sb.Store64(o64, 0xFFFF_FFFF_FFFF_FFFF, Unordered)
    Assert(sb.Load64(
        o64,
        Unordered,
    ) == 0xFFFF_FFFF_FFFF_FFFF && sb.Load64(o64, SeqCst) == 0xFFFF_FFFF_FFFF_FFFF)
    Assert(sb.FetchAdd64(o64, 1) == 0xFFFF_FFFF_FFFF_FFFF && sb.Load64(o64, Unordered) == 0)
    Assert(sb.FetchSub64(o64, 1) == 0 && sb.Load64(o64, Unordered) == 0xFFFF_FFFF_FFFF_FFFF)
    Assert(sb.FetchAnd64(
        o64,
        0xFF00_0000_0000_00FF,
    ) == 0xFFFF_FFFF_FFFF_FFFF && sb.Load64(o64, Unordered) == 0xFF00_0000_0000_00FF)
    Assert(sb.FetchOr64(
        o64,
        0x0000_0001_0000_0000,
    ) == 0xFF00_0000_0000_00FF && sb.Load64(o64, Unordered) == 0xFF00_0001_0000_00FF)
    Assert(sb.FetchXor64(
        o64,
        0xFF00_0000_0000_0000,
    ) == 0xFF00_0001_0000_00FF && sb.Load64(o64, Unordered) == 0x0000_0001_0000_00FF)
    sb.Store64(o64, 0x0123_4567_89AB_CDEF, SeqCst)
    Assert(sb.Swap64(o64, 5) == 0x0123_4567_89AB_CDEF)
    c64a := sb.CompareExchange64(o64, 4, 6)
    Assert(!c64a.ok && c64a.value == 5)
    c64b := sb.CompareExchange64(o64, 5, 6)
    Assert(c64b.ok && c64b.value == 5 && sb.Load64(o64, Unordered) == 6)
    Assert(SbUntouched(&sb, o64, 8))

    // Mixed widths over the same bytes (little-endian).
    sb.Store32(o32, 0x4433_2211, Unordered)
    Assert(sb.Load8(o32, Unordered) == 0x11 && sb.Load8(
        o32 + 3,
        Unordered,
    ) == 0x44 && sb.Load16(o32 + 2, Unordered) == 0x4433)
    Assert(sb.FetchAdd8(o32 + 1, 1) == 0x22 && sb.Load32(o32, SeqCst) == 0x4433_2311)
}

test "SharedBytes Copy overlapping up/down, Fill, Sub, and FromAtomic" {
    var holder := SbBuf256(bytes: [0xA5; 256])
    sb := SharedBytes.FromMut(mut holder.bytes)

    for i in 0..10 {
        sb.Store32(16 + i * 4, Cast[u32](i + 1), Unordered)
    }
    dst := 80
    sb.Copy32(dst, &sb, 16, 10)
    for i in 0..10 {
        Assert(sb.Load32(dst + i * 4, Unordered) == Cast[u32](i + 1))
    }
    Assert(SbUntouched(&sb, dst, 40))

    // Overlap moving up: must copy highest element first.
    sb.Copy32(dst + 8, &sb, dst, 8)
    expect_up: [10]u32 = [1, 2, 1, 2, 3, 4, 5, 6, 7, 8]
    for i in 0..10 {
        Assert(sb.Load32(dst + i * 4, Unordered) == expect_up[i])
    }
    // Overlap moving down: must copy lowest element first.
    sb.Copy32(dst, &sb, dst + 4, 9)
    expect_down: [10]u32 = [2, 1, 2, 3, 4, 5, 6, 7, 8, 8]
    for i in 0..10 {
        Assert(sb.Load32(dst + i * 4, Unordered) == expect_down[i])
    }
    Assert(SbUntouched(&sb, dst, 40))

    // Fill at each width + count 0.
    sb.Fill8(160, 0x11, 3)
    sb.Fill16(176, 0x2222, 3)
    sb.Fill32(192, 0x3333_3333, 3)
    sb.Fill64(208, 0x4444_4444_4444_4444, 3)
    sb.Fill32(240, 0, 0)
    Assert(sb.Load8(
        160,
        Unordered,
    ) == 0x11 && sb.Load8(162, Unordered) == 0x11 && SbUntouched(&sb, 160, 3))
    Assert(sb.Load16(180, Unordered) == 0x2222 && SbUntouched(&sb, 176, 6))
    Assert(sb.Load32(200, Unordered) == 0x3333_3333 && SbUntouched(&sb, 192, 12))
    Assert(sb.Load64(224, Unordered) == 0x4444_4444_4444_4444 && SbUntouched(&sb, 208, 24))
    Assert(sb.Load8(240, Unordered) == 0xA5)

    // Sub view and cross-view copy.
    sub := sb.Sub(208, 232)
    Assert(sub.Len() == 24 && sub.Load64(0, Unordered) == 0x4444_4444_4444_4444)
    abuf := NewSbAtomic24()
    asb := SharedBytes.FromAtomic(&abuf.bytes)
    asb.Copy64(0, &sub, 0, 3)
    Assert(asb.Load64(16, SeqCst) == 0x4444_4444_4444_4444)
}

SbWorker(sb: &SharedBytes, rounds: int) {
    for _ in 0..rounds {
        _ = sb.FetchAdd32(0, 1)
        _ = sb.FetchAdd8(4, 1)
        _ = sb.FetchAdd64(8, 1)
    }
}

SbTearWriter(sb: &SharedBytes, rounds: int) {
    var i: u64 = 1
    for i <= Cast[u64](rounds) {
        pat := (i << 32) | i
        sb.Store64(32, pat, Unordered)
        i += 1
    }
}

SbTearReader(sb: &SharedBytes, rounds: int, bad: &Atomic[u32]) {
    for _ in 0..rounds {
        v := sb.Load64(32, Unordered)
        lo := v & 0xFFFF_FFFF
        hi := v >> 32
        if lo != hi {
            bad.Store(1, Release)
        }
    }
}

test "SharedBytes concurrent RMW and tear-free 64-bit loads across tasks" (sys: &System) {
    var holder := SbBuf256(bytes: [0; 256])
    sb := SharedBytes.FromMut(mut holder.bytes)
    bad := Atomic[u32].New(0)
    scope s := sys.io.Scope() {
        for _ in 0..4 {
            s.go SbWorker(&sb, 5_000)
        }
        s.go SbTearWriter(&sb, 20_000)
        s.go SbTearReader(&sb, 20_000, &bad)
    }
    Assert(sb.Load32(0, SeqCst) == 20_000)
    Assert(sb.Load8(4, SeqCst) == Trunc[u8](20_000 % 256))
    Assert(sb.Load8(5, SeqCst) == 0)
    Assert(sb.Load64(8, SeqCst) == 20_000)
    Assert(bad.Load(Acquire) == 0)
}

test "SharedBytes zero-count Copy and Fill on empty byte slice do not panic" {
    var empty: [0]u8 = []
    sb := SharedBytes.FromMut(mut empty)
    sb.Fill8(0, 0xAA, 0)
    sb.Fill16(0, 0xAABB, 0)
    sb.Fill32(0, 0xAABB_CCDD, 0)
    sb.Fill64(0, 0x1122_3344_5566_7788, 0)
    sb.Copy8(0, &sb, 0, 0)
    sb.Copy16(0, &sb, 0, 0)
    sb.Copy32(0, &sb, 0, 0)
    sb.Copy64(0, &sb, 0, 0)
    var aligned: [8]u8 = [0; 8]
    sb2 := SharedBytes.FromMut(mut aligned)
    odd := sb2.Sub(1, 1)
    odd.Fill16(0, 0, 0)
    odd.Fill32(0, 0, 0)
    odd.Fill64(0, 0, 0)
    odd.Copy16(0, &odd, 0, 0)
    odd.Copy32(0, &odd, 0, 0)
    odd.Copy64(0, &odd, 0, 0)
}
