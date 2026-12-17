// Why: UTF-8 to UTF-16 conversion needs a single-vector masked decoding step
// that handles mixed 1-, 2-, and 3-byte UTF-8 sequences in one table lookup
// and byte shuffle.
//
// What: Utf8To16Step, with its compile-time lookup tables StepIndex and StepShuf.
//
// How: the 12-bit mask of scalar-ending bytes in a 16-byte load indexes
// StepIndex to select a 16-byte shuffle mask row from StepShuf plus consumed
// byte count and produced UTF-16 unit count.

/// The step over v, sixteen bytes from the start of a scalar: how many bytes
/// it read, how many UTF-16 units it made, and the units in the low lanes of
/// units (the lanes past wrote are unspecified; callers store all eight and
/// let the next step overwrite the tail). read is 0 when the first scalar is
/// four bytes. On valid UTF-8 the units are exact; read is never more than 12.
/// O(1); allocates nothing. Hosted targets only.
export Utf8To16Step(v: Vec[u8, 16]): (read: int, wrote: int, units: Vec[u16, 8]) {
    lead := ((v & Vec[u8, 16].Splat(0xC0)) != Vec[u8, 16].Splat(0x80)).Bits()
    idx_tab := &StepIndex
    e := idx_tab[Cast[int]((lead >> 1) & 0xFFF)]
    if e == 0 {
        return (read: 0, wrote: 0, units: Vec[u16, 8].Zero())
    }
    id := Cast[int](e & 0x3FF)
    shuf := &StepShuf
    p := Lookup16[16](Vec[u8, 16].FromSlice(shuf, id * 16), v)
    var u := Vec[u16, 8].Zero()
    if id < StepWide {
        w := p.Reinterpret[u16, 8]()
        u = (w & Vec[u16, 8].Splat(0x7F)) | ((w & Vec[u16, 8].Splat(0x1F00)) >> 2)
    } else {
        w := p.Reinterpret[u32, 4]()
        d := (w & Vec[
            u32,
            4,
        ].Splat(0x7F)) | ((w & Vec[
            u32,
            4,
        ].Splat(0x3F00)) >> 2) | ((w & Vec[u32, 4].Splat(0x0F0000)) >> 4)
        u = d.Reinterpret[u8, 16]().Shuffle(
            Vec[u8, 16].Zero(),
            [0, 1, 4, 5, 8, 9, 12, 13, 16, 16, 16, 16, 16, 16, 16, 16],
        ).Reinterpret[u16, 8]()
    }
    return (read: Cast[int]((e >> 10) & 0xF), wrote: Cast[int](e >> 14), units: u)
}

const StepIndex: [4096]u32 = StepIndexRows()
const StepShuf: [10080]u8 = StepShufRows()
const StepWide: int = 510

StepShufRows(): [10080]u8 {
    var t: [10080]u8 = [0x80; 10080]
    for k in 1..9 {
        for bits in 0..(1 << k) {
            row := ((1 << k) - 2 + bits) * 16
            var s := 0
            for j in 0..k {
                z := 1 + ((bits >> j) & 1)
                if s + z <= 16 {
                    t[row + 2 * j] = Trunc[u8](s + z - 1)
                    if z == 2 {
                        t[row + 2 * j + 1] = Trunc[u8](s)
                    }
                }
                s += z
            }
        }
    }
    var p := 1
    for k in 1..5 {
        for digits in 0..3 * p {
            row := (StepWide + (3 * p - 3) / 2 + digits) * 16
            var s := 0
            var d := digits
            for j in 0..k {
                z := 1 + d % 3
                d = d / 3
                t[row + 4 * j] = Trunc[u8](s + z - 1)
                if z >= 2 {
                    t[row + 4 * j + 1] = Trunc[u8](s + z - 2)
                }
                if z == 3 {
                    t[row + 4 * j + 2] = Trunc[u8](s)
                }
                s += z
            }
        }
        p = 3 * p
    }
    return t
}

StepIndexRows(): [4096]u32 {
    var t: [4096]u32 = [0; 4096]
    for mask in 0..4096 {
        var ka := 0
        var ba := 0
        var ra := 0
        var kb := 0
        var bb := 0
        var rb := 0
        var pb := 1
        var a_open := true
        var b_open := true
        var start := 0
        for j in 0..12 {
            if (mask >> j) & 1 != 0 {
                z := j - start + 1
                start = j + 1
                if a_open && z <= 2 && ka < 8 {
                    if z == 2 {
                        ra = ra | (1 << ka)
                    }
                    ka += 1
                    ba += z
                } else {
                    a_open = false
                }
                if b_open && z <= 3 && kb < 4 {
                    rb += (z - 1) * pb
                    pb = 3 * pb
                    kb += 1
                    bb += z
                } else {
                    b_open = false
                }
            }
        }
        if ka > 0 && ba >= bb {
            t[mask] = Trunc[u32](((1 << ka) - 2 + ra) | (ba << 10) | (ka << 14))
        } else if kb > 0 {
            t[mask] = Trunc[u32]((StepWide + (pb - 3) / 2 + rb) | (bb << 10) | (kb << 14))
        }
    }
    return t
}
