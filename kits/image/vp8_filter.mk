// Why: prediction uses the original reconstructed samples while the display
// must use the filtered ones. Filtering early changes later predictions.
// What: VP8 keyframe loop filter, including segment and mode adjustments.
// How: retain a level and an interior flag in one byte per macroblock, then
// walk the planes in raster order following RFC 6386 sections 9 and 15.

struct Vp8Filter {
    simple: bool
    level: int
    sharpness: int
    intra: int
    blocks: int
}

ReadVp8Filter(b: mut Vp8Bool): Vp8Filter {
    simple := b.ReadBit(128) != 0
    level := b.ReadBits(6)
    sharpness := b.ReadBits(3)
    var intra := 0
    var blocks := 0
    if b.ReadBit(128) != 0 && b.ReadBit(128) != 0 {
        // The other reference frames and modes belong to inter frames.
        for i in 0..8 {
            if b.ReadBit(128) != 0 {
                delta := int(b.ReadSigned(6))
                if i == 0 { intra = delta }
                if i == 4 { blocks = delta }
            }
        }
    }
    return Vp8Filter(simple, level, sharpness, intra, blocks)
}

Vp8Filter.Control(self, segment: int, absolute: bool, small: bool, residual: bool): u8 {
    level := segment + (if absolute { 0 } else { self.level }) + self.intra + (if small { self.blocks } else { 0 })
    if level <= 0 { return 0 }
    strength := if level > 63 { 63 } else { level }
    return Trunc[u8](if small || residual { strength | 128 } else { strength })
}

struct EdgeFilter {
    simple: bool
    interior: int
    limit: int
    variance: int
    inner: bool
}

Vp8Filter.Edge(self, control: u8): EdgeFilter {
    level := int(control & 63)
    var interior := level
    if self.sharpness != 0 {
        interior >>= if self.sharpness > 4 { 2 } else { 1 }
        if interior > 9 - self.sharpness { interior = 9 - self.sharpness }
        if interior < 1 { interior = 1 }
    }
    variance := if level >= 40 { 2 } else if level >= 15 { 1 } else { 0 }
    return EdgeFilter(
        simple: self.simple, interior, limit: 2 * level + interior, variance, inner: (control & 128) != 0,
    )
}

Vp8Filter.Apply(self, plane: mut []u8, size: int, columns: int, rows: int, controls: []u8) {
    stride := columns * size
    for y in 0..rows {
        for x in 0..columns {
            control := controls[y * columns + x]
            if control == 0 { continue }
            edge := self.Edge(control)
            base := (y * stride + x) * size
            // Vertical boundaries precede horizontal ones in each block.
            edge.Lines(plane, base, size, 1, stride, x > 0)
            edge.Lines(plane, base, size, stride, 1, y > 0)
        }
    }
}

EdgeFilter.Lines(
    self,
    plane: mut []u8,
    base: int,
    size: int,
    across: int,
    along: int,
    outer: bool,
) {
    if outer {
        for i in 0..size {
            self.Adjust(plane, base + i * along, across, true)
        }
    }
    if self.inner {
        for j in 1..size / 4 {
            start := base + j * 4 * across
            for i in 0..size {
                self.Adjust(plane, start + i * along, across, false)
            }
        }
    }
}

Vp8Distance(a: int, b: int): int {
    return if a < b { b - a } else { a - b }
}

SignedByte(v: int): int {
    return if v < -128 { -128 } else if v > 127 { 127 } else { v }
}

// at is the sample immediately after the boundary. Step by one along a
// row or by one stride down a column. All four neighbors on each side
// are present because reconstruction covers whole macroblocks.
EdgeFilter.Adjust(self, p: mut []u8, at: int, step: int, outer: bool) {
    l0 := int(p[at - step])
    l1 := int(p[at - 2 * step])
    r0 := int(p[at])
    r1 := int(p[at + step])
    span := self.limit + (if outer { 4 } else { 0 })
    if 2 * Vp8Distance(l0, r0) + Vp8Distance(l1, r1) / 2 > span { return }
    if !self.simple {
        for i in 1..4 {
            l := at - i * step
            r := at + i * step
            if Vp8Distance(int(p[l]), int(p[l - step])) > self.interior { return }
            if Vp8Distance(int(p[r]), int(p[r - step])) > self.interior { return }
        }
    }
    narrow := self.simple || Vp8Distance(
        l1,
        l0,
    ) > self.variance || Vp8Distance(r1, r0) > self.variance
    var delta := 3 * (r0 - l0)
    if narrow || outer { delta += SignedByte(l1 - r1) }
    if outer && !narrow {
        // Smooth a block edge with weights in the ratio 3 : 2 : 1.
        strength := SignedByte(delta)
        for i in 0..3 {
            change := ((3 - i) * 9 * strength + 63) >> 7
            l := at - (i + 1) * step
            r := at + i * step
            p[l] = ClampByte(int(p[l]) + change)
            p[r] = ClampByte(int(p[r]) - change)
        }
        return
    }
    // Asymmetric rounding makes a half step favor the right sample.
    right := SignedByte(delta + 4) >> 3
    left := SignedByte(delta + 3) >> 3
    p[at - step] = ClampByte(l0 + left)
    p[at] = ClampByte(r0 - right)
    if !narrow {
        half := (right + 1) >> 1
        p[at - 2 * step] = ClampByte(l1 + half)
        p[at + step] = ClampByte(r1 - half)
    }
}
