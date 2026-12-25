// Why: safe IterMut over slices, lists, Map, HeapMap and TextMap must yield
// each live element or value once as a mutable reference without aliasing or
// losing elements across empty, sparse and rehashed tables.
// What: unit tests for SliceIterMut, MapIterMut and TextMapIterMut on Slice,
// List, HeapList, Map, HeapMap and TextMap.
// How: mutates elements through for loops and explicit Next calls, checks
// persistence across removals, heap growth and linear values inside HeapList.

linear struct TiRes {
    id: int
}

struct TiItem {
    k: int
    v: int
}

test "Slice.IterMut mutates arrays, slices, List and HeapList in order" (sys: &System) {
    var empty: [0]int = []
    var seen_empty := 0
    for _ in empty.IterMut() {
        seen_empty += 1
    }
    Assert(seen_empty == 0)

    var arr := [1, 2, 3, 4]
    var weight := 10
    for x in arr.IterMut() {
        *x += weight
        weight += 10
    }
    Assert(arr[0] == 11 && arr[1] == 22 && arr[2] == 33 && arr[3] == 44)

    var s := mut arr[1..3]
    var it := s.IterMut()
    a := it.Next().Must()
    b := it.Next().Must()
    Assert(it.Next().IsNone())
    *a *= 2
    *b += 5
    Assert(arr[1] == 44 && arr[2] == 38)

    var list := List[TiItem].New(sys.arena)
    for i in 0..5 {
        try list.Push(TiItem(k: i, v: i * 10))
    }
    for item in list.IterMut() {
        item.v += item.k + 1
    }
    for i in 0..5 {
        Assert(list[i].v == i * 11 + 1)
    }

    var hl := HeapList[TiItem].New(sys.heap.Alloc())
    defer hl.Free(sys.heap.Alloc())
    for i in 0..6 {
        try hl.Push(sys.heap.Alloc(), TiItem(k: i, v: 100))
    }
    for item in hl.IterMut() {
        item.v -= item.k
    }
    for i in 0..6 {
        Assert(hl[i].v == 100 - i)
    }
}

test "Slice.IterMut works on linear elements inside HeapList" (sys: &System) {
    a := sys.heap.Alloc()
    var hl := HeapList[TiRes].New(a)
    onerr hl.FreeEach(a, fn(r: TiRes) {
        TiRes(..) := r
    })
    for i in 1..5 {
        t := TiRes(id: i)
        onerr {
            TiRes(..) := t
        }
        try hl.Push(a, t)
    }
    for r in hl.IterMut() {
        r.id *= 10
    }
    var sum := 0
    for TiRes(id) := hl.Pop() {
        sum += id
    }
    hl.FreeEmpty(a)
    Assert(sum == 100)
}

test "Map.IterMut and HeapMap.IterMut mutate live values after removals" (sys: &System) {
    var m := Map[int, int].New(sys.arena)
    Assert(m.IterMut().Next().IsNone())

    for i in 0..40 {
        try m.Set(i, i * 2)
    }
    for i in 0..40 {
        if i % 3 == 0 {
            _ = m.Remove(&i)
        }
    }
    var visited := 0
    for (key: k, value: v) in m.IterMut() {
        *v += *k
        visited += 1
    }
    Assert(visited == m.Len())
    for i in 0..40 {
        if i % 3 == 0 {
            Assert(m.Get(&i).IsNone())
        } else {
            Assert(*m.Get(&i).Must() == i * 3)
        }
    }

    a := sys.heap.Alloc()
    var hm := HeapMap[int, HeapText].New(a)
    defer hm.Free(a)
    for i in 0..20 {
        var t := HeapText.New(a)
        onerr t.Free(a)
        try t.Set(a, "v")
        try hm.Set(a, i, t)
    }
    for (key: k, value: v) in hm.IterMut() {
        if *k % 2 == 0 {
            try v.Push(a, "!")
        }
    }
    for i in 0..20 {
        want := if i % 2 == 0 { "v!" } else { "v" }
        Assert(hm.Get(&i).Must().Str() == want)
    }
}

test "TextMap.IterMut handles inline and long heap keys" (sys: &System) {
    a := sys.heap.Alloc()
    var tm := TextMap[int].New(a)
    defer tm.Free(a)
    Assert(tm.IterMut().Next().IsNone())

    try {
        tm.Set(a, "short", 10)
        tm.Set(a, "a-much-longer-heap-allocated-key-name", 20)
        tm.Set(a, "gone", 99)
    }
    _ = tm.Remove(a, "gone")

    var count := 0
    for (key: k, value: v) in tm.IterMut() {
        *v += k.Len()
        count += 1
    }
    Assert(count == 2)
    Assert(*tm.Get("short").Must() == 15)
    Assert(*tm.Get("a-much-longer-heap-allocated-key-name").Must() == 57)
}
