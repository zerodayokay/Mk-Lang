// Why: VP8 has one chroma sample per 2 by 2 luma pixels.
// What: convert the decoded VP8 planes to straight RGB8.
// How: interpolate at quarter-sample offsets in both axes, clamping
// at the visible edges. Match libwebp's fixed-point BT.601 rounding.

Chroma(p: []u8, a: int, b: int, c: int, d: int): int {
    return (9 * int(p[a]) + 3 * (int(p[b]) + int(p[c])) + int(p[d]) + 8) >> 4
}

// Each pixel is closest to x/2. The other sample is to the left for
// even coordinates and to the right for odd ones, except at an edge.
Neighbor(x: int, size: int): int {
    if x == 0 || (x + 1 == size && (x & 1) == 1) {
        return x >> 1
    }
    return if (x & 1) == 0 { (x >> 1) - 1 } else { (x >> 1) + 1 }
}

Vp8Rgb(dst: mut []u8, w: int, h: int, yy: []u8, uu: []u8, vv: []u8, stride: int) {
    chroma := stride >> 1
    var at := 0
    for y in 0..h {
        row := (y >> 1) * chroma
        other := Neighbor(y, h) * chroma
        for x in 0..w {
            col := x >> 1
            next := Neighbor(x, w)
            u := Chroma(uu, row + col, row + next, other + col, other + next)
            v := Chroma(vv, row + col, row + next, other + col, other + next)
            luma := (int(yy[y * stride + x]) * 19077) >> 8
            dst[at] = ClampByte((luma + ((26149 * v) >> 8) - 14234) >> 6)
            dst[at + 1] = ClampByte((luma - ((6419 * u) >> 8) - ((13320 * v) >> 8) + 8708) >> 6)
            dst[at + 2] = ClampByte((luma + ((33050 * u) >> 8) - 17685) >> 6)
            at += 3
        }
    }
}
