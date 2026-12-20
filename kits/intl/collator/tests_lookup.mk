// Why: zero marks the unused last scalar in a short table entry. An
// actual U+0000 following that entry still needs its own lookup.
// What: observable short matches for tailoring and DUCET contractions.
// How: give U+0000 a nonzero primary weight in a private copy of the
// full provider. Check ordinary comparison and materialized keys.

import blob
import locale

ObserveZero(a: &Arena, tag: str, prefix: str, longer: str): OutOfMemory|locale.InvalidLocale!void {
    var p := blob.BakedFull()
    data := try a.Slice[u8](p.uca.Len())
    data.CopyFrom(p.uca)
    single := blob.SubOff(data[..], 0) + 4
    Assert(blob.U32(data[..], single) == 0)
    offset := int(blob.U32(data[..], single + 4))
    weight := blob.SubOff(data[..], 2) + 4 + 6 * offset
    data[weight] = 1
    data[weight + 1] = 0x40
    p.uca = data[..]
    loc := try locale.LookupMatcher(a, &p, &[tag], "en")
    c := try Collator.New(a, &p, &loc, CollatorOptions.Default())
    Assert(try c.Compare(a, "x", "x\0") < 0)
    Assert(try c.Compare(a, prefix, longer) < 0)
    x := try c.SortKey(a, a, prefix)
    y := try c.SortKey(a, a, longer)
    Assert(x.Compare(&y).Must() < 0)
}

test "Collator preserves a zero scalar after a DUCET pair" (sys: &System) {
    try ObserveZero(sys.arena, "en", "L·", "L·\0")
}

test "Collator preserves a zero scalar after a one-scalar tailoring" (sys: &System) {
    try ObserveZero(sys.arena, "lt", "y", "y\0")
}

// Every row is its own lookup witness. Inspect neighboring gaps using
// the table order and exercise every two-scalar entry with a third
// scalar that never ends a contraction in either bundled provider.
AssertMapping(got: ?Mapping, table: []u8, off: int, width: int) {
    v := got.Must()
    Assert(v.width == width && v.ce_off == int(blob.U32(table, off)))
    Assert(v.ce_cnt == int(blob.U8(table, off + 4)) && v.flags == blob.U8(table, off + 5))
}

test "Collator resolves all singles, gaps, pairs, triples and shorter prefixes" (sys: &System) {
    for p in [blob.BakedFull(), blob.BakedMinimal()] {
        loc := try locale.LookupMatcher(sys.arena, &p, &["en"], "en")
        c := try Collator.New(sys.arena, &p, &loc, CollatorOptions.Default())
        uca := p.uca
        so := blob.SubOff(uca, 0)
        singles := blob.TableCount(uca, so, 12)
        var gaps := 0
        for i in 0..singles {
            off := so + 4 + 12 * i
            cp := blob.U32(uca, off)
            AssertMapping(LookupSingle(&p, cp), uca, off + 4, 1)
            if i + 1 < singles && cp + 1 < blob.U32(uca, off + 12) {
                Assert(LookupSingle(&p, cp + 1).IsNone())
                gaps += 1
            }
        }
        Assert(gaps > 0 && LookupSingle(&p, 0x10FFFF).IsNone())
        co := blob.SubOff(uca, 1)
        contracts := blob.TableCount(uca, co, 20)
        var pairs := 0
        var triples := 0
        for i in 0..contracts {
            off := co + 4 + 20 * i
            x := blob.U32(uca, off)
            y := blob.U32(uca, off + 4)
            z := blob.U32(uca, off + 8)
            Assert(z != 0x10FFFF && c.MayContract(x))
            if z == 0 {
                AssertMapping(LookupContract(&p, x, y, 0), uca, off + 12, 2)
                AssertMapping(LookupContract(&p, x, y, 0x10FFFF), uca, off + 12, 2)
                pairs += 1
            } else {
                AssertMapping(LookupContract(&p, x, y, z), uca, off + 12, 3)
                triples += 1
            }
        }
        Assert(LookupContract(&p, 97, 98, 99).IsNone())
        if p.is_minimal {
            Assert(singles == 991 && contracts == 0)
        } else {
            Assert(singles == 38443 && pairs == 956 && triples == 8)
        }
        try sys.Print("singles={singles} gaps={gaps} pairs={pairs} triples={triples}\n", (
            singles, gaps, pairs, triples,
        ))
    }
}

test "Collator uses the selected provider for ASCII contractions and sparse singles" (sys: &System) {
    a := sys.arena
    full := blob.BakedFull()
    var p := full
    data := try a.Slice[u8](full.uca.Len())
    data.CopyFrom(full.uca)
    // Replace the first pair L + middle dot with !!, still first in
    // sorted order. The single-scalar entries do not change here.
    co := blob.SubOff(full.uca, 1) + 4
    Assert(blob.U32(full.uca, co) == 76 && blob.U32(full.uca, co + 4) == 183)
    data[co] = b'!'
    data[co + 4] = b'!'
    p.uca = data[..]
    loc := try locale.LookupMatcher(a, &p, &["en"], "en")
    orig := try Collator.New(a, &full, &loc, CollatorOptions.Default())
    custom := try Collator.New(a, &p, &loc, CollatorOptions.Default())
    want := try orig.BuildCEs(a, "L·")
    got := try custom.BuildCEs(a, "!!")
    Assert(want.Len() > 0 && got.Len() == want.Len())
    for i in 0..got.Len() {
        Assert(want[i].p == got[i].p && want[i].s == got[i].s && want[i].t == got[i].t)
    }
    // A sparse provider with its first two slots moved to other code
    // points must not be indexed by code point alone.
    var sparse := blob.BakedMinimal()
    var table: [48]u8 = Zero()
    table[0] = 20
    table[20] = 2
    table[24] = 1
    table[28] = 5
    table[36] = 3
    table[40] = 7
    sparse.uca = table[..]
    Assert(LookupSingle(&sparse, 0).IsNone())
    Assert(LookupSingle(&sparse, 1).Must().ce_off == 5)
    Assert(LookupSingle(&sparse, 2).IsNone())
    Assert(LookupSingle(&sparse, 3).Must().ce_off == 7)
    sparse.uca = table[..47]
    Assert(LookupSingle(&sparse, 1).IsNone())
    Assert(LookupContract(&sparse, 1, 2, 3).IsNone())
}
