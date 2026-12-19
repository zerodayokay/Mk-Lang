// Why: packing, removal and a failed growth must agree on which entry
// comes next and which value a key owns.
// What: fuzz_indexmap_history checks IndexMap and HeapIndexMap against a
// fixed-array model after every operation, including before a retry.
// How: one byte chooses the hash mode and heap request to refuse. Each later byte
// chooses an operation and one of 32 keys. The model slides entries down
// on removal and appends new keys, with no hashing, tombstones or growth.

import std.coll
import std.mem
import std.testing

struct Model {
    keys: [32]int
    values: [32]int
    n: int
}

Model.Find(&self, key: int): int {
    for i in 0..self.n {
        if self.keys[i] == key {
            return i
        }
    }
    return self.n
}

Model.Check(&self, m: &coll.HeapIndexMap[int, int], r: &coll.IndexMap[int, int]) {
    Assert(m.Len() == self.n && r.Len() == self.n)
    var it := r.Iter()
    var i := 0
    for (key, value) in m.Iter() {
        e := it.Next().Must()
        Assert(i < self.n && *key == self.keys[i] && *value == self.values[i])
        Assert(*e.key == *key && *e.value == *value)
        Assert(*m.Get(key).Must() == *value && *r.Get(key).Must() == *value)
        i += 1
    }
    Assert(i == self.n && it.Next().IsNone())
}

Model.CheckOld(&self, i: int, old: ?int) {
    Assert(old.IsSome() == (i < self.n))
    if value := old {
        Assert(value == self.values[i])
    }
}

Model.WriteHeap(
    &self,
    m: mut coll.HeapIndexMap[int, int],
    a: &Alloc,
    op: int,
    i: int,
    key: int,
    step: int,
): OutOfMemory!void {
    if op == 0 {
        var e := m.Entry(&key)
        Assert(e.Found() == (i < self.n))
        if v := e.Value() {
            Assert(*v == self.values[i])
            *v = step
        } else {
            _ = try e.Insert(a, key, step)
        }
        Assert(e.Found() && *e.Value().Must() == step)
    } else if op == 1 {
        v := try m.Ensure(a, key, step)
        Assert(*v == if i < self.n { self.values[i] } else { step })
        *v += 1
    } else if op == 4 {
        try m.Set(a, key, step)
    } else {
        self.CheckOld(i, try m.Replace(a, key, step))
    }
}

History(sys: &System, data: []u8) {
    at := if data.Len() == 0 { -1 } else { int(data[0]) % 16 }
    c := mem.Counting.New(sys.heap.Alloc())
    f := mem.Failing.New(c.Alloc(), at)
    a := f.Alloc()
    keyed := data.Len() > 0 && (int(data[0]) & 16) != 0
    seed := HashKey.Of(1, 2)
    var m := if keyed {
        coll.HeapIndexMap[int, int].NewKeyed(a, seed)
    } else {
        coll.HeapIndexMap[int, int].New(a)
    }
    var r := if keyed {
        coll.IndexMap[int, int].NewKeyed(sys.arena, seed)
    } else {
        coll.IndexMap[int, int].New(sys.arena)
    }
    var model := Zero[Model]()
    model.Check(&m, &r)
    Assert(f.Requests() == 0)
    for step in 1..data.Len() {
        if step > 256 {
            break
        }
        op := int(data[step]) >> 5
        key := int(data[step]) & 31
        i := model.Find(key)
        found := i < model.n
        requests := f.Requests()
        Assert(m.Has(&key) == found && r.Has(&key) == found)
        if op == 3 || op == 7 {
            model.CheckOld(i, m.Remove(&key))
            model.CheckOld(i, r.Remove(&key))
            if found {
                model.n -= 1
                for j in i..model.n {
                    model.keys[j] = model.keys[j + 1]
                    model.values[j] = model.values[j + 1]
                }
            }
            Assert(!m.Has(&key) && !r.Has(&key))
        } else if op == 5 {
            if found {
                *m.GetMut(&key).Must() += 1
                *r.GetMut(&key).Must() += 1
                model.values[i] += 1
            } else {
                Assert(m.GetMut(&key).IsNone() && r.GetMut(&key).IsNone())
            }
        } else if op == 6 {
            var it := r.IterMut()
            var j := 0
            for (key: k, value: v) in m.IterMut() {
                e := it.Next().Must()
                Assert(j < model.n && *k == model.keys[j] && *e.key == *k)
                *v += j + 1
                *e.value += j + 1
                model.values[j] += j + 1
                j += 1
            }
            Assert(j == model.n && it.Next().IsNone())
        } else {
            bytes := c.Bytes()
            live := c.Live()
            model.WriteHeap(mut m, a, op, i, key, step) else {
                Assert(!found && f.Failed() == 1 && f.Requests() == at + 1)
                Assert(c.Bytes() == bytes && c.Live() == live)
                model.Check(&m, &r)
                Assert(!m.Has(&key))
                model.WriteHeap(mut m, a, op, i, key, step).Must()
            }
            if op == 1 {
                v := r.Ensure(key, step).Must()
                expected := if found { model.values[i] } else { step }
                Assert(*v == expected)
                *v += 1
                model.values[i] = expected + 1
            } else {
                if op == 0 {
                    var e := r.Entry(&key)
                    Assert(e.Found() == found)
                    if v := e.Value() {
                        Assert(*v == model.values[i])
                        *v = step
                    } else {
                        _ = e.Insert(key, step).Must()
                    }
                    Assert(e.Found() && *e.Value().Must() == step)
                } else if op == 4 {
                    r.Set(key, step).Must()
                } else {
                    model.CheckOld(i, r.Replace(key, step).Must())
                }
                model.values[i] = step
            }
            if !found {
                model.keys[i] = key
                model.n += 1
            }
        }
        model.Check(&m, &r)
        if found || op == 3 || op >= 5 {
            Assert(f.Requests() == requests)
        }
    }
    m.Free(a)
    Assert(c.Live() == 0 && c.Bytes() == 0)
}

test "fuzz_indexmap_history" (sys: &System) {
    testing.FuzzSys(sys, History)
}
