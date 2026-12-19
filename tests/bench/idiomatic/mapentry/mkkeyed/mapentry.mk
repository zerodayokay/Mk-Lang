// mapentry, Mk keyed, idiomatic standard library.
// Why: interning pays to compute a token only on a key's first visit.
// What: mapentry, Mk keyed, with a u64 key and token in a growing map.
// How: use a per-process HashKey for SipHash-1-3. Keep each map in
// a fresh sub-arena. Fold all tokens in visit order into a wrapping sum.

Mix(x: u64): u64 {
    var z := x
    z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9
    z = (z ^ (z >> 27)) *% 0x94d049bb133111eb
    return z ^ (z >> 31)
}

Round(h: &Arena, keys: int, passes: int, seed: u64, hash: HashKey): OutOfMemory!u64 {
    var a := try h.Sub()
    defer a.Free()
    var ids := Map[u64, u64].NewKeyed(&a, hash)
    var sum: u64 = 0
    var pos: u64 = 0
    for _ in 0..passes {
        var st := seed
        for _ in 0..keys {
            st = st +% 0x9e3779b97f4a7c15
            k := Mix(st)
            pos = pos +% 1
            var slot := ids.Entry(&k)
            if token := slot.Value() {
                sum = sum +% pos *% *token
                continue
            }
            token := try slot.Insert(k, Mix(k ^ pos))
            sum = sum +% pos *% *token
        }
    }
    return sum +% Trunc[u64](ids.Len())
}

export Main(sys: &System): Canceled|OutOfMemory|ParseError|WriteError!void {
    keys := Cast[int](try sys.args[1].ParseInt())
    passes := Cast[int](try sys.args[2].ParseInt())
    rounds := Cast[int](try sys.args[3].ParseInt())
    seed := Cast[u64](try sys.args[4].ParseInt())
    hash := try HashKey.New(sys.io)
    var total: u64 = 0
    for i in 0..rounds {
        total = total +% try Round(sys.arena, keys, passes, seed +% Trunc[u64](i), hash)
    }
    var out := sys.Stdout()
    try Print(mut out, "{total}\n", (total))
}
