// Why: a long line may arrive a byte at a time.
// What: checks of LineSource's newline search, counters and UTF-8 boundaries.
// How: count the bytes through the next newline, or the entire search span
// when it is absent, across all refills of a real Reader.

test "textkit searches each byte once across fragmented lines" (sys: &System) {
    for length in [64, 4096] {
        try CheckFragments(sys, length)
    }
}

CheckFragments(sys: &System, length: int): Error!void {
    var data := Text.New(sys.arena)
    try data.Push("a\n\n")
    for _ in 0..length {
        try data.Push("x")
    }
    try data.Push("\r\nb\nlast\r")
    expected: [5]str = ["a", "", data.Str()[3..3 + length], "b", "last\r"]
    for size in [1, 4, 11, 8192] {
        var reader := Reader.Of(data.Str().AsBytes())
        var src := try LineSource.New(sys.arena, mut reader, size)
        if size == 1 {
            // The source reserves four bytes for split UTF-8 scalars.
            // This fixture is ASCII, so one byte can hold a complete scalar.
            src.chunk = try sys.arena.Slice[u8](1)
        }
        var searched := 0
        var n := 0
        for {
            line := try src.NextWith(sys.arena, fn(s: str): ?int {
                if i := s.Find("\n") {
                    searched += i + 1
                    return some(i)
                }
                searched += s.Len()
                return none
            }) else break
            Assert(n < expected.Len() && line == expected[n])
            n += 1
            Assert(src.LineNumber() == n)
        }
        counts := src.Counts()
        Assert(n == expected.Len() && counts.bytes == data.Str().Len())
        Assert(counts.newlines == 4 && counts.returns == 1)
        try sys.Print(
            "fragment {size}, input {counts.bytes}, searched {searched}\n",
            (size, counts, searched),
        )
        Assert(searched == counts.bytes)
    }
}

test "textkit reports the first invalid line after complete UTF-8 lines" (sys: &System) {
    // Complete two-, three- and four-byte scalars, CRLF and an empty line.
    // A final incomplete scalar and an invalid continuation both fail on 4.
    bytes: [17]u8 = [
        0xC3,
        0xA9,
        13,
        10,
        10,
        0xE2,
        0x82,
        0xAC,
        0xF0,
        0x9F,
        0x98,
        0x80,
        10,
        97,
        0xC3,
        40,
        10,
    ]
    for end in [15, 17] {
        for size in 4..19 {
            var reader := Reader.Of(bytes[..end])
            var src := try LineSource.New(sys.arena, mut reader, size)
            for expected in ["é", "", "€😀"] {
                line := try src.Next(sys.arena) else { "missing valid line" }
                Assert(line == expected)
            }
            match src.Next(sys.arena) {
                err(BadUtf8(line)) { Assert(line == 4) }
                _ { Assert(false) }
            }
            Assert(src.LineNumber() == 3 && src.Counts().returns == 1)
        }
    }
}
