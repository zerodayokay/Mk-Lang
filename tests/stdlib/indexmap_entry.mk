// Why: a failed expansion must leave an entry usable and both inputs
// with the caller, including when the next attempt also fails.
// What: refusal and retry for Entry.Insert and Reserve on both ordered maps.
// How: Requests exercises every request on the successful path. Reserve
// one extra key before every insert in the second pass so only Reserve
// can grow the map. In either pass check the prefix and release order.

import std.coll
import std.mem

HeapEntries(f: &mem.Failing, c: &mem.Counting, persistent: bool, reserve: bool) {
    a := f.Alloc()
    var m := coll.HeapIndexMap[Ticket, Ticket].NewKeyed(a, HashKey.Of(1, 2))
    var n := 0
    for i in 0..65 {
        key := Ticket(id: i)
        value := Ticket(id: i + 1)
        live := c.Live()
        bytes := c.Bytes()
        cap := m.Cap()
        if reserve {
            m.Reserve(a, 1) else {
                Assert(c.Live() == live && c.Bytes() == bytes && m.Cap() == cap)
                CheckHeap(&m, &key, &value, i)
                m.Reserve(a, 1) else {
                    Assert(persistent && c.Live() == live && c.Bytes() == bytes && m.Cap() == cap)
                    CheckHeap(&m, &key, &value, i)
                    Ticket(..) := key
                    Ticket(..) := value
                    break
                }
                Assert(!persistent)
            }
        }
        requests := f.Requests()
        probe := Ticket(id: i)
        var e := m.Entry(&probe)
        Assert(!e.Found() && e.Value().IsNone())
        _ = e.Insert(a, key, value) else {
            Assert(!reserve && !e.Found() && e.Value().IsNone())
            Assert(c.Live() == live && c.Bytes() == bytes && key.id == i && value.id == i + 1)
            // Retry the same entry with the same linear inputs.
            _ = e.Insert(a, key, value) else {
                Assert(persistent && !e.Found() && e.Value().IsNone())
                Assert(c.Live() == live && c.Bytes() == bytes && m.Cap() == cap)
                CheckHeap(&m, &key, &value, i)
                Ticket(..) := probe
                Ticket(..) := key
                Ticket(..) := value
                break
            }
            Assert(!persistent)
        }
        Assert(e.Found() && e.Value().Must().id == i + 1)
        Assert(!reserve || f.Requests() == requests)
        requests_after := f.Requests()
        var hit := m.Entry(&probe)
        Assert(hit.Found() && hit.Value().Must().id == i + 1 && f.Requests() == requests_after)
        Ticket(..) := probe
        n += 1
    }
    Assert(m.Len() == n && (persistent || n == 65))
    released := Cell[int].New(0)
    m.FreeEach(a, fn(key: Ticket, value: Ticket) {
        Ticket(id: k) := key
        Ticket(id: v) := value
        Assert(k == released.Load() && v == k + 1)
        released.Store(k + 1)
    })
    Assert(released.Load() == n)
}

ArenaEntries(f: &mem.Failing, c: &mem.Counting, persistent: bool, reserve: bool) {
    var arena := Arena.NewIn(f.Alloc()) else {
        Assert(c.Live() == 0 && c.Bytes() == 0)
        Arena.NewIn(f.Alloc()) else {
            Assert(persistent)
            return
        }
    }
    defer arena.Free()
    var m := coll.IndexMap[int, int].NewKeyed(&arena, HashKey.Of(3, 4))
    for i in 0..513 {
        cap := m.Cap()
        if reserve {
            m.Reserve(1) else {
                Assert(m.Cap() == cap)
                CheckArena(&m, i)
                m.Reserve(1) else {
                    Assert(persistent && m.Cap() == cap)
                    CheckArena(&m, i)
                    return
                }
                Assert(!persistent)
            }
        }
        requests := f.Requests()
        var e := m.Entry(&i)
        _ = e.Insert(i, i + 1) else {
            Assert(!reserve && !e.Found() && e.Value().IsNone())
            _ = e.Insert(i, i + 1) else {
                Assert(persistent && !e.Found() && e.Value().IsNone() && m.Cap() == cap)
                CheckArena(&m, i)
                return
            }
            Assert(!persistent)
        }
        Assert(e.Found() && *e.Value().Must() == i + 1)
        Assert(!reserve || f.Requests() == requests)
    }
    CheckArena(&m, 513)
}

test "indexmap_history retries the same entry and reserved growth" (sys: &System) {
    for reserve in [false, true] {
        heap := Requests(sys.heap, fn(f: &mem.Failing, c: &mem.Counting, persistent: bool) {
            HeapEntries(f, c, persistent, reserve)
        })
        arena := Requests(sys.heap, fn(f: &mem.Failing, c: &mem.Counting, persistent: bool) {
            ArenaEntries(f, c, persistent, reserve)
        })
        try sys.Print(
            "reserve {reserve}, request positions heap {heap}, arena {arena}\n",
            (reserve, heap, arena),
        )
    }
}
