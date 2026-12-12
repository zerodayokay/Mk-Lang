// Why: the calculator must keep its base even when the value exceeds the
// fixed scratch space of decimal formatting.
// What: parsing, output and digit limits on long signed decimal literals.
// How: generate the input across the conversion threshold and the script
// reader's buffer size. A shorter digit budget must reject the same value.

test "long decimal literals print every digit in the requested base" (sys: &System) {
    for n in [20_000, 20_001, 65_537] {
        var arena := try Arena.New(sys.heap)
        defer arena.Free()
        var number := Text.New(&arena)
        try number.Push("-")
        for _ in 0..n / 10 + 1 {
            try number.Push("9876543210")
        }
        literal := number.Str()[..n + 1]
        tok := Token(text: literal, column: 3)
        v := try ParseNumber(&arena, tok, n)
        var out := Text.New(&arena)
        var writer := out.Writer()
        try PrintValue(&arena, mut writer, &v, 10)
        Assert(out.Str().Len() == n + 2)
        Assert(out.Str()[..n + 1] == literal && out.Str().EndsWith("\n"))
        _ = ParseNumber(&arena, tok, n - 1) else e {
            match e {
                TooManyDigits(column, limit) {
                    Assert(column == 3 && limit == n - 1)
                }
                _ { Assert(false) }
            }
            continue
        }
        Assert(false)
    }
}
