// Why: a VP8L copy can refer to a pixel several rows above or to the right.
// What: all 120 near distances and a palette image with repeated rows.
// How: check offsets at a fixed stride from RFC 9649 and compare the
// libwebp 1.6 fixture with the original formula at every position.

const RepeatedRows: [86]u8 = [
    0x52, 0x49, 0x46, 0x46, 0x4E, 0x00, 0x00, 0x00, 0x57, 0x45, 0x42, 0x50,
    0x56, 0x50, 0x38, 0x4C, 0x41, 0x00, 0x00, 0x00, 0x2F, 0x1F, 0x00, 0x08,
    0x10, 0x0F, 0x70, 0x6E, 0xFF, 0x1F, 0x51, 0x5E, 0x8E, 0xFD, 0x39, 0xC6,
    0x11, 0x0E, 0x35, 0x01, 0x80, 0x34, 0x8C, 0x20, 0xF4, 0xE1, 0x87, 0x8E,
    0xF2, 0xDB, 0xC7, 0x20, 0x7B, 0x7D, 0x06, 0x88, 0xE8, 0xBF, 0xC2, 0xB6,
    0x6D, 0x90, 0x8E, 0x79, 0x77, 0x40, 0x19, 0x1C, 0x6A, 0x69, 0x08, 0x54,
    0xCB, 0xE1, 0x27, 0x7D, 0xD4, 0x49, 0x9F, 0xB1, 0x37, 0xFD, 0xF5, 0x7F,
    0x15, 0x00,
]

test "VP8L distances cover the full two-dimensional neighborhood" {
    expected: [120]int = [
        97, 1, 98, 96, 194, 2, 195, 193, 99, 95, 196, 192,
        291, 3, 292, 290, 100, 94, 293, 289, 197, 191, 388, 4,
        389, 387, 101, 93, 294, 288, 390, 386, 198, 190, 485, 391,
        385, 295, 287, 5, 486, 484, 102, 92, 487, 483, 199, 189,
        392, 384, 488, 482, 296, 286, 582, 6, 583, 581, 103, 91,
        584, 580, 200, 188, 489, 481, 393, 383, 585, 579, 297, 285,
        679, 7, 680, 678, 490, 480, 104, 90, 586, 578, 394, 382,
        681, 677, 201, 187, 682, 676, 298, 284, 587, 577, 491, 479,
        8, 683, 675, 395, 381, 105, 202, 588, 576, 299, 684, 674,
        492, 478, 396, 685, 673, 589, 575, 493, 686, 672, 590, 687,
    ]
    for i, n in expected {
        Assert(DistCodeToOffset(i + 1, 97) == n)
    }
    Assert(DistCodeToOffset(4, 1) == 1)
    Assert(DistCodeToOffset(121, 97) == 1)
    Assert(DistCodeToOffset(500, 97) == 380)
}

test "VP8L distances reconstruct repeating two-color rows" (sys: &System) {
    pic := try DecodeWebp(sys.arena, &RepeatedRows, DefaultLimits)
    Assert(pic.width == 32 && pic.height == 33)
    colors: [2][4]u8 = [[71, 254, 114, 57], [219, 218, 94, 255]]
    for y in 0..33 {
        for x in 0..32 {
            k := (x * y + x / 13 + 3 * y / 5) % 2
            for c in 0..4 {
                Assert(pic.data[(32 * y + x) * 4 + c] == colors[k][c])
            }
        }
    }
}
