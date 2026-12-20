// Why: selecting one rank or a prefix must preserve every other element,
// including owned values and equal keys on opposite sides of a cut.
// What: models for Partition, SelectNth and TopK, comparison bounds, bad
// comparators, zero-size and owned elements and compile-time evaluation.
// How: tests_sort.mk's seven key patterns and tagged elements, an independent
// insertion sort on keys, guard slots, and the test heap's leak check.

SelectionPermutation(buf: []TsP16, original: []TsP16, n: int) {
    Assert(buf[0].id == -1 && buf[n + 1].id == -1)
    var seen := [false; 80]
    for x in buf[1..n + 1] {
        Assert(0 <= x.id && x.id < n && !seen[x.id])
        Assert(x.k == original[1 + x.id].k)
        seen[x.id] = true
    }
}

test "selection agrees with every rank and prefix of an independent sorted model" {
    var seed: u64 = 13
    for n in 0..81 {
        for shape in 0..7 {
            var original := [TsP16(k: 0, id: -1); 82]
            var sorted := [0; 80]
            for i in 0..n {
                k := TsKeyAt(shape, i, n, mut seed, 81)
                original[i + 1] = TsP16(k, id: i)
                var j := i
                for j > 0 && k < sorted[j - 1] {
                    sorted[j] = sorted[j - 1]
                    j -= 1
                }
                sorted[j] = k
            }
            for rank in -1..(n + 2) {
                var buf := original
                xs := mut buf[1..n + 1]
                valid := xs.SelectNth(rank, TsOrd[TsP16])
                Assert(valid == (rank >= 0 && rank < n))
                if valid {
                    Assert(xs[rank].k == sorted[rank])
                    for i, x in xs {
                        Assert(i >= rank || x.k <= sorted[rank])
                        Assert(i <= rank || x.k >= sorted[rank])
                    }
                } else {
                    for i, x in xs {
                        Assert(x.id == i)
                    }
                }
                SelectionPermutation(buf[..], original[..], n)

                var work := original
                ys := mut work[1..n + 1]
                k := ys.TopK(rank, TsOrd[TsP16])
                Assert(k == if rank < 0 { 0 } else if rank > n { n } else { rank })
                for i in 0..k {
                    Assert(ys[i].k == sorted[i])
                }
                if k == 0 {
                    for i, x in ys {
                        Assert(x.id == i)
                    }
                }
                SelectionPermutation(work[..], original[..], n)
            }
            var part := original
            items := mut part[1..n + 1]
            calls := Cell[int].New(0)
            cut := items.Partition(fn(p: &TsP16): bool {
                Assert(p.id >= 0)
                calls.Store(calls.Load() + 1)
                return p.k % 2 == 0
            })
            Assert(calls.Load() == n && cut >= 0 && cut <= n)
            for i, x in items {
                Assert((i < cut) == (x.k % 2 == 0))
            }
            SelectionPermutation(part[..], original[..], n)
        }
    }
}

test "selection bounds comparisons on sorted, reverse, equal, periodic and hostile inputs" (sys: &System) {
    n := 4_097
    var seed: u64 = 7
    var original := try sys.arena.Slice[int](n)
    var xs := try sys.arena.Slice[int](n)
    var sorted := try sys.arena.Slice[int](n)
    for shape in 0..7 {
        for i in 0..n {
            original[i] = TsKeyAt(shape, i, n, mut seed, n)
        }
        xs.CopyFrom(original[..])
        calls := Cell[int].New(0)
        Assert(xs.SelectNth(n / 2, fn(x: &int, y: &int): bool {
            calls.Store(calls.Load() + 1)
            return *x < *y
        }))
        Assert(calls.Load() <= (12 + 2 * BitLen(n)) * n)
        if shape == 2 {
            Assert(calls.Load() <= 2 * n + 12)
        }
        middle := xs[n / 2]
        sorted.CopyFrom(original[..])
        full := Cell[int].New(0)
        sorted.Sort(fn(x: &int, y: &int): bool {
            full.Store(full.Load() + 1)
            return *x < *y
        })
        Assert(middle == sorted[n / 2])
        xs.Sort(TsLess)
        for i in 0..n {
            Assert(xs[i] == sorted[i])
        }
        xs.CopyFrom(original[..])
        calls.Store(0)
        Assert(xs.TopK(3, fn(x: &int, y: &int): bool {
            calls.Store(calls.Load() + 1)
            return *x < *y
        }) == 3)
        Assert(calls.Load() <= 3 * n)
        for i in 0..3 {
            Assert(xs[i] == sorted[i])
        }
        if shape == 4 {
            Assert(calls.Load() < full.Load())
        }

        xs.CopyFrom(original[..])
        calls.Store(0)
        Assert(xs.TopK(n - 1, fn(x: &int, y: &int): bool {
            calls.Store(calls.Load() + 1)
            return *x < *y
        }) == n - 1)
        Assert(calls.Load() <= full.Load())
        for i in 0..n {
            Assert(xs[i] == sorted[i])
        }
    }

    // Striding by four permutes 0..37. The splits exhaust the budget
    // with 17 at the middle, so finishing the residual range matters.
    var stride := [0; 37]
    for i in 0..37 {
        stride[i] = (4 * i) % 37
    }
    Assert(stride.SelectNth(18, TsLess))
    Assert(stride[18] == 18)
    for i in 0..18 {
        Assert(stride[i] < 18 && stride[36 - i] > 18)
    }

    // Always true puts each pivot at the far end. The budget must stop
    // this sequence of splits before a quadratic number of comparisons.
    for i in 0..n {
        xs[i] = i
    }
    bad := Cell[int].New(0)
    Assert(xs.SelectNth(0, fn(x: &int, y: &int): bool {
        bad.Store(bad.Load() + 1)
        return true
    }))
    Assert(bad.Load() <= (12 + 2 * BitLen(n)) * n)
    xs.Sort(TsLess)
    for i in 0..n {
        Assert(xs[i] == i)
    }
}

test "selection preserves owned elements even under inconsistent comparisons" (sys: &System) {
    a := sys.heap.Alloc()
    for hostile in [false, true] {
        var xs := HeapList[Box[int]].New(a)
        defer xs.Free(a)
        for i in 0..257 {
            b := try Box[int].New(a, i)
            xs.Push(a, b) else e {
                b.Free(a)
                fail e
            }
        }
        Assert(xs.Partition(fn(x: &Box[int]): bool { return *x.Ref() % 2 == 0 }) == 129)
        Assert(xs.SelectNth(128, fn(x: &Box[int], y: &Box[int]): bool {
            return hostile || *x.Ref() < *y.Ref()
        }))
        if !hostile {
            Assert(*xs[128].Ref() == 128)
        }
        for k in [3, 257] {
            Assert(xs.TopK(k, fn(x: &Box[int], y: &Box[int]): bool {
                return hostile || *x.Ref() < *y.Ref()
            }) == k)
            if !hostile {
                for i in 0..k {
                    Assert(*xs[i].Ref() == i)
                }
            }
        }
        var seen := [false; 257]
        for i in 0..257 {
            id := *xs[i].Ref()
            Assert(!seen[id])
            seen[id] = true
        }
    }
}

SelectionDigest(): int {
    var xs := [0; 41]
    for i in 0..41 {
        xs[i] = 40 - i
    }
    cut := xs.Partition(fn(x: &int): bool { return *x < 15 })
    Assert(xs.SelectNth(19, TsLess))
    middle := xs[19]
    Assert(xs.TopK(4, TsLess) == 4)
    return cut * 10_000 + middle * 100 + xs[3]
}

const SelectionAtCompileTime = SelectionDigest()

test "selection runs at compile time and handles zero-size elements" {
    Assert(SelectionAtCompileTime == 151_903 && SelectionDigest() == SelectionAtCompileTime)
    var xs := [ThUnit(); 33]
    Assert(xs.Partition(fn(x: &ThUnit): bool { return true }) == 33)
    Assert(xs.SelectNth(20, fn(x: &ThUnit, y: &ThUnit): bool { return false }))
    Assert(xs.TopK(4, fn(x: &ThUnit, y: &ThUnit): bool { return false }) == 4)
}

// Three-word rows cross both the insertion and partition thresholds.
// The order breaks ties by id, so every rank has one exact answer.
struct SelectionRow {
    price: int
    id: int
    count: int
}

RowBefore(x: &SelectionRow, y: &SelectionRow): bool {
    if x.count != y.count { return x.count > y.count }
    if x.price != y.price { return x.price < y.price }
    return x.id < y.id
}

test "selection preserves three-word rows at the heap and insertion cutoffs" {
    Assert(SizeOf[SelectionRow]() == 24)
    for n in [6, 12, 13, 23, 24, 25, 49, 50, 99] {
        var input := [SelectionRow(price: -1, id: -1, count: -1); 101]
        var sorted := input
        for i in 0..n {
            row := SelectionRow(price: (i * 17) % 5, id: i, count: (i * 7) % 3)
            input[i + 1] = row
            var j := i
            for j > 0 && RowBefore(&row, &sorted[j - 1]) {
                sorted[j] = sorted[j - 1]
                j -= 1
            }
            sorted[j] = row
        }
        for k in [n / 2 - 1, n / 2, n / 2 + 1, n - 1, n, 0x7fff_ffff_ffff_ffff] {
            var buf := input
            xs := mut buf[1..n + 1]
            take := xs.TopK(k, RowBefore)
            Assert(take == if k < n { k } else { n })
            var seen := [false; 99]
            for i, row in xs {
                Assert(row.id >= 0 && row.id < n && !seen[row.id])
                seen[row.id] = true
                original := input[row.id + 1]
                Assert(row.price == original.price && row.count == original.count)
                Assert(i >= take || row.id == sorted[i].id)
            }
            Assert(buf[0].id == -1 && buf[n + 1].id == -1)
        }
    }
}
