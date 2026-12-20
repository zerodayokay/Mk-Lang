// Why: shortening a route must preserve every visit, including duplicates.
// What: exhaustive small walks and the largest and first rejected batches.
// How: enumerate all walks of up to seven stops on three coordinates and
// compare the multiset, dock endpoints and travel cost after the exchanges.

Histogram(xs: []int): [3]int {
    var counts := [0, 0, 0]
    for n in xs {
        counts[n] += 1
    }
    return counts
}

test "depot route keeps the stops and never adds distance" {
    var variants := 1
    for n in 0..8 {
        for code in 0..variants {
            var xs: [9]int = Zero()
            var rest := code
            for i in 1..n + 1 {
                xs[i] = rest % 3
                rest /= 3
            }
            old := Length(xs[..n + 2])
            prev := Histogram(xs[..n + 2])
            Improve(mut xs[..n + 2])
            Assert(xs[0] == 0 && xs[n + 1] == 0)
            Assert(Length(xs[..n + 2]) <= old)
            after := Histogram(xs[..n + 2])
            for i in 0..3 {
                Assert(prev[i] == after[i])
            }
        }
        variants *= 3
    }
}

test "depot manifest enforces its limit before publishing a batch" (sys: &System) {
    var ar := try Arena.New(sys.heap)
    defer ar.Free()
    var input := Text.New(sys.arena)
    for _ in 0..Limit {
        try input.Push("4095 ")
    }
    mark := ar.Mark()
    batch := try Locations(&ar, input.Str())
    Assert(batch.Len() == Limit && batch[Limit - 1] == 4095)
    ar.Rewind(mark)
    try input.Push("1")
    _ = Locations(&ar, input.Str()) else {
        ar.Trim()
        return
    }
    Assert(false)
}
