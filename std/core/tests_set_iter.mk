// Why: removing members leaves gaps and shrinking the table moves members.
// What: tests of Set.Len and Set.Iter across insertion, deletion and reuse.
// How: compare each walk with a membership array, ignoring slot order.

CheckSetWalk(s: &Set[int], want: []bool) {
    var seen: [257]bool = Zero()
    var n := 0
    var it: SetIter[int] = s.Iter()
    for x := it.Next() {
        Assert(want[*x] && !seen[*x])
        seen[*x] = true
        n += 1
    }
    Assert(it.Next().IsNone() && s.Len() == n)
    for i in 0..want.Len() {
        Assert(seen[i] == want[i])
    }
}

test "Set.Iter visits exactly Len distinct members through churn, shrink and clear" (sys: &System) {
    for keyed in [false, true] {
        var s := if keyed {
            Set[int].NewKeyed(sys.arena, HashKey.Of(31, 97))
        } else {
            Set[int].New(sys.arena)
        }
        var want: [257]bool = Zero()
        CheckSetWalk(&s, &want)
        for i in 0..257 {
            k := i * 31 % 257
            Assert(try s.Add(k) && !try s.Add(k))
            want[k] = true
            CheckSetWalk(&s, &want)
        }
        try s.Reserve(2000)
        for i in 0..257 {
            if i % 61 != 0 {
                Assert(s.Remove(&i) && !s.Remove(&i))
                want[i] = false
            }
        }
        CheckSetWalk(&s, &want)
        s.ShrinkToFit()
        CheckSetWalk(&s, &want)
        s.Clear()
        Assert(s.Len() == 0 && s.Iter().Next().IsNone())
        s.ShrinkToFit()
        Assert(s.Cap() == 0 && s.Len() == 0 && s.Iter().Next().IsNone())
        Assert(try s.Add(7))
        Assert(s.Len() == 1 && *s.Iter().Next().Must() == 7)
    }
}

test "Set.Iter borrows a zero-size member and yields it once" (sys: &System) {
    var s := Set[TmZ].New(sys.arena)
    Assert(try s.Add(TmZ()) && !try s.Add(TmZ()) && s.Len() == 1)
    var it := s.Iter()
    x := it.Next().Must()
    Assert(it.Next().IsNone() && x.Eq(&TmZ()))
    Assert(s.Remove(&TmZ()) && s.Len() == 0 && s.Iter().Next().IsNone())
}
