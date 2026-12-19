// Why: an exhausted allocator can refuse the retry too, even when an
// insertion already obtained part of its new storage.
// What: exhaustive request failures for HeapIndexMap and IndexMap.
// How: count requests on a clean run, then refuse each in turn, once and
// persistently. Check the prefix before retry and who owns every item.

import std.coll
import std.mem

// All keys collide. The hash cannot distinguish a stale index entry.
linear struct Ticket {
    id: int
}

impl Hash for Ticket {
    Hash(&self, h: mut Hasher) {
        h.U64(1)
    }
}

impl Eq for Ticket {
    Eq(&self, other: &Ticket): bool {
        return self.id == other.id
    }
}

CheckHeap(
    m: &coll.HeapIndexMap[Ticket, Ticket],
    key: &Ticket,
    value: &Ticket,
    n: int,
) {
    Assert(key.id == n && value.id == n + 1)
    Assert(m.Len() == n && !m.Has(key))
    var i := 0
    for e in m.Iter() {
        Assert(e.key.id == i && e.value.id == i + 1)
        Assert(m.Get(e.key).Must().id == i + 1)
        i += 1
    }
    Assert(i == n)
}

HeapRun(f: &mem.Failing, c: &mem.Counting, persistent: bool) {
    a := f.Alloc()
    var m := coll.HeapIndexMap[Ticket, Ticket].New(a)
    var n := 0
    for i in 0..65 {
        key := Ticket(id: i)
        value := Ticket(id: i + 1)
        live := c.Live()
        bytes := c.Bytes()
        m.Set(a, key, value) else {
            Assert(c.Live() == live && c.Bytes() == bytes && f.Failed() == 1)
            CheckHeap(&m, &key, &value, n)
            // Retry with the same linear key and value.
            m.Set(a, key, value) else {
                Assert(persistent && c.Live() == live && c.Bytes() == bytes)
                CheckHeap(&m, &key, &value, n)
                Ticket(..) := key
                Ticket(..) := value
                break
            }
            Assert(!persistent)
        }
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

CheckArena(m: &coll.IndexMap[int, int], n: int) {
    Assert(m.Len() == n && !m.Has(&n))
    var i := 0
    for (key, value) in m.Iter() {
        Assert(*key == i && *value == i + 1 && *m.Get(key).Must() == *value)
        i += 1
    }
    Assert(i == n)
}

ArenaRun(f: &mem.Failing, c: &mem.Counting, persistent: bool) {
    var arena := Arena.NewIn(f.Alloc()) else {
        Assert(c.Live() == 0 && c.Bytes() == 0 && f.Failed() == 1)
        Arena.NewIn(f.Alloc()) else {
            Assert(persistent)
            return
        }
    }
    defer arena.Free()
    var m := coll.IndexMap[int, int].New(&arena)
    // Arena growth may hold partial allocations until Free. Only the
    // logical contents of the map have to be unchanged before a retry.
    for i in 0..513 {
        m.Set(i, i + 1) else {
            Assert(f.Failed() == 1)
            CheckArena(&m, i)
            m.Set(i, i + 1) else {
                Assert(persistent)
                CheckArena(&m, i)
                return
            }
            Assert(!persistent)
        }
    }
    CheckArena(&m, 513)
}

Requests(heap: &Heap, const run: fn(&mem.Failing, &mem.Counting, bool)): int {
    c := mem.Counting.New(heap.Alloc())
    probe := mem.Failing.New(c.Alloc(), -1)
    run(&probe, &c, false)
    Assert(probe.Requests() > 1 && probe.Failed() == 0 && c.Live() == 0 && c.Bytes() == 0)
    for at in 0..probe.Requests() {
        once := mem.Failing.New(c.Alloc(), at)
        run(&once, &c, false)
        Assert(once.Failed() == 1 && c.Live() == 0 && c.Bytes() == 0)
        always := mem.Failing.NewFrom(c.Alloc(), at)
        run(&always, &c, true)
        Assert(always.Failed() == 2 && c.Live() == 0 && c.Bytes() == 0)
    }
    return probe.Requests()
}

test "indexmap_history retries each allocation under transient and persistent refusal" (sys: &System) {
    heap := Requests(sys.heap, HeapRun)
    arena := Requests(sys.heap, ArenaRun)
    try sys.Print("request positions: heap {heap}, arena {arena}\n", (heap, arena))
}
