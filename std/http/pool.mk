// Why: a client that reconnects for every request pays a handshake each
// time; kept-alive connections (RFC 9112 9.3) must be shared between tasks
// without one task's long read blocking the others.
//
// What: Slot and SlotState, the table of slots inside the Client (NewSlots,
// SlotAt, FreeSlots), Client.Claim, which takes a slot for an origin, and
// Release.
//
// How: a connection lives in one Slot of the client for its whole life, and
// an Exchange's Line holds a raw pointer to its slot (mem_slot.mk). A slot
// is claimed by a compare-and-swap on its busy word, and only the task
// that claimed it locks its state. More below.

// So a connection never moves between the client and an Exchange's arena,
// and Close marks the slot idle or empties it. The table is MaxSlots slots
// built from nested pairs, so Close can release each by destructuring. A
// request that finds every slot busy gets a connection of its own, which
// its Exchange closes.

import std.net
import std.raw
import std.time

// MaxSlots is the number of inline connection slots inside Client.
const MaxSlots = 16

// MaxPoolSlots caps the total number of pooled HTTP/1.1 connections a Client
// may configure (via idle_connections or max_idle_total).
const MaxPoolSlots = 4096

// SlotState is a slot's connection, its origin, and when it went idle.
struct SlotState {
    conn: ?net.Conn
    key: Origin
    since: ?time.Instant
}

// Slot is one pooled connection. busy is 1 while a task owns the slot.
// The compare-and-swap that sets it is the acquire edge, and the Store(0) that
// clears it the release edge: every write the owner made to st, the
// connection and its idle time included, happens before the next owner's
// claim reads them (raw.Atomic's operations are seq_cst, which is both).
struct Slot {
    busy: raw.Atomic[u32]
    st: Mutex[SlotState]
}

// Pair is two of a kind: the slot table is Pair nested four deep.
struct Pair[T] {
    a: T
    b: T
}

NewSlot(): Slot {
    return Slot(busy: raw.Atomic[u32].New(0), st: Mutex[SlotState].New(SlotState(conn: none, key: Origin(b: [0; 280], n: -1), since: none)))
}

NewSlots2(): Pair[Slot] {
    return Pair[Slot](a: NewSlot(), b: NewSlot())
}

NewSlots4(): Pair[Pair[Slot]] {
    return Pair[Pair[Slot]](a: NewSlots2(), b: NewSlots2())
}

NewSlots8(): Pair[Pair[Pair[Slot]]] {
    return Pair[Pair[Pair[Slot]]](a: NewSlots4(), b: NewSlots4())
}

// NewSlots is an empty table of MaxSlots slots.
NewSlots(): Pair[Pair[Pair[Pair[Slot]]]] {
    return Pair[Pair[Pair[Pair[Slot]]]](a: NewSlots8(), b: NewSlots8())
}

// SlotAt is slot i of the table, i in 0..MaxSlots.
SlotAt(p: &Pair[Pair[Pair[Pair[Slot]]]], i: int): &Slot from p {
    q := if i & 8 == 0 { &p.a } else { &p.b }
    r := if i & 4 == 0 { &q.a } else { &q.b }
    s := if i & 2 == 0 { &r.a } else { &r.b }
    return if i & 1 == 0 { &s.a } else { &s.b }
}

// FreeSlot releases a slot's connection without speaking to the peer.
FreeSlot(s: Slot) {
    Slot(busy: _, st) := s
    SlotState(conn, key: _, since: _) := st.Into()
    DropConn(conn)
}

FreeSlots2(p: Pair[Slot]) {
    Pair(a, b) := p
    FreeSlot(a)
    FreeSlot(b)
}

FreeSlots4(p: Pair[Pair[Slot]]) {
    Pair(a, b) := p
    FreeSlots2(a)
    FreeSlots2(b)
}

FreeSlots8(p: Pair[Pair[Pair[Slot]]]) {
    Pair(a, b) := p
    FreeSlots4(a)
    FreeSlots4(b)
}

// FreeSlots releases every slot of the table.
FreeSlots(p: Pair[Pair[Pair[Pair[Slot]]]]) {
    Pair(a, b) := p
    FreeSlots8(a)
    FreeSlots8(b)
}

// Claim is a slot a request took: its index (-1 when every slot is busy)
// and whether it holds an idle connection of the request's origin.
struct Claim {
    slot: int
    reused: bool
}

// PoolTotal is the configured total pool capacity, clamped to 0..MaxPoolSlots.
Client.PoolTotal(&self): int {
    raw_total := if self.limits.max_idle_total > 0 { self.limits.max_idle_total } else { self.limits.idle_connections }
    if raw_total <= 0 {
        return 0
    }
    return if raw_total > MaxPoolSlots { MaxPoolSlots } else { raw_total }
}

// PoolPerOrigin is the configured per-origin idle cap, clamped to 0..total.
Client.PoolPerOrigin(&self, total: int): int {
    po := self.limits.max_idle_per_origin
    if po <= 0 || po > total {
        return total
    }
    return po
}

// LoadedSlotCount is the number of slots currently addressable without
// allocating extra storage.
Client.LoadedSlotCount(&self): int {
    total := self.PoolTotal()
    if total <= MaxSlots {
        return total
    }
    es := self.extra_slots.Load()
    if raw.IsNull(es) {
        return MaxSlots
    }
    avail := MaxSlots + ExtraSlotLen(es)
    return if total < avail { total } else { avail }
}

// ActiveSlotCount ensures the extra slab is allocated when the configured pool
// exceeds MaxSlots, falling back to MaxSlots on OutOfMemory.
Client.ActiveSlotCount(&self): int {
    total := self.PoolTotal()
    if total <= MaxSlots {
        return total
    }
    var es := self.extra_slots.Load()
    if raw.IsNull(es) {
        want := total - MaxSlots
        slab := AllocExtraSlots(self.heap.Alloc(), want) else {
            return MaxSlots
        }
        if self.extra_slots.Cas(raw.Null[SlotSlab](), slab) {
            es = slab
        } else {
            FreeExtraSlots(self.heap.Alloc(), slab)
            es = self.extra_slots.Load()
        }
    }
    if raw.IsNull(es) {
        return MaxSlots
    }
    avail := MaxSlots + ExtraSlotLen(es)
    return if total < avail { total } else { avail }
}

// PoolSlotAt returns slot i (0..ActiveSlotCount) of the client's pool.
Client.PoolSlotAt(&self, i: int): &Slot from self {
    if i < MaxSlots {
        return SlotAt(&self.slots, i)
    }
    return ExtraSlotAt(self, self.extra_slots.Load(), i - MaxSlots)
}

// Claim takes a slot for key: an idle connection of key's origin when one
// is there, not idle past the limit, and reuse is asked, else an empty
// slot, else the first idle slot of another origin (or of key's own when
// reuse is not asked), emptied; -1 when every slot is busy. Idle connections
// past the limit are closed on the way.
Client.Claim(&self, io: Io, key: Origin, reuse: bool): Claim {
    n := self.ActiveSlotCount()
    if key.n < 0 || n <= 0 {
        return Claim(slot: -1, reused: false)
    }
    now := time.Now(io)
    pg := self.pool_lock.Lock(io.NoCancel()) else {
        Panic("http.Client: a NoCancel lock was cancelled")
    }
    var empty := -1
    var other := -1
    for i in 0..n {
        s := self.PoolSlotAt(i)
        if s.busy.Load() != 0 {
            continue
        }
        var g := s.st.Lock(io.NoCancel()) else {
            Panic("http.Client: a NoCancel lock was cancelled")
        }
        st := g.Mut()
        if st.conn.IsSome() {
            var stale := true
            if t := st.since {
                stale = now.Since(t).Nanos() >= self.limits.idle.Nanos()
            }
            if stale {
                DropConn(Replace(mut st.conn, none))
            }
        }
        has := st.conn.IsSome()
        mine := reuse && has && OriginEq(&st.key, &key)
        g.Unlock()
        if mine {
            s.busy.Store(1)
            pg.Unlock()
            return Claim(slot: i, reused: true)
        }
        if !has && empty < 0 {
            empty = i
        } else if has && other < 0 {
            other = i
        }
    }
    if empty >= 0 {
        self.PoolSlotAt(empty).busy.Store(1)
        pg.Unlock()
        return Claim(slot: empty, reused: false)
    }
    if other >= 0 {
        s := self.PoolSlotAt(other)
        {
            var g := s.st.Lock(io.NoCancel()) else {
                Panic("http.Client: a NoCancel lock was cancelled")
            }
            defer g.Unlock()
            DropConn(Replace(mut g.Mut().conn, none))
        }
        s.busy.Store(1)
        pg.Unlock()
        return Claim(slot: other, reused: false)
    }
    pg.Unlock()
    return Claim(slot: -1, reused: false)
}

// ClaimIdle takes the slot of an idle connection of key's origin, not idle
// past the limit, and returns its index, or -1 with no slot taken. With
// HTTP/2 on, such a connection is one whose server chose http/1.1 by ALPN,
// so it is used before a new connection is dialled.
Client.ClaimIdle(&self, io: Io, key: Origin): int {
    n := self.LoadedSlotCount()
    if key.n < 0 || n <= 0 {
        return -1
    }
    now := time.Now(io)
    pg := self.pool_lock.Lock(io.NoCancel()) else {
        Panic("http.Client: a NoCancel lock was cancelled")
    }
    for i in 0..n {
        s := self.PoolSlotAt(i)
        if s.busy.Load() != 0 {
            continue
        }
        mine: bool
        {
            g := s.st.Lock(io.NoCancel()) else {
                Panic("http.Client: a NoCancel lock was cancelled")
            }
            defer g.Unlock()
            st := g.Ref()
            var fresh := false
            if t := st.since {
                fresh = now.Since(t).Nanos() < self.limits.idle.Nanos()
            }
            mine = fresh && st.conn.IsSome() && OriginEq(&st.key, &key)
        }
        if mine {
            s.busy.Store(1)
            pg.Unlock()
            return i
        }
    }
    pg.Unlock()
    return -1
}

// Release ends a request's hold on slot s without checking per-origin caps
// (used on discard/abandon paths or when keep is false).
Release(s: &Slot, io: Io, keep: bool): ?net.Conn {
    out: ?net.Conn
    {
        var g := s.st.Lock(io.NoCancel()) else {
            Panic("http.Client: a NoCancel lock was cancelled")
        }
        defer g.Unlock()
        st := g.Mut()
        kept := keep && st.conn.IsSome()
        if kept {
            st.since = some(time.Now(io))
        }
        out = if kept { none } else { Replace(mut st.conn, none) }
    }
    s.busy.Store(0)
    return out
}

// ReleaseTo ends a request's hold on slot s in client c, enforcing
// max_idle_per_origin when keeping the connection for reuse.
ReleaseTo(c: &Client, s: &Slot, io: Io, keep: bool): ?net.Conn {
    if !keep {
        return Release(s, io, false)
    }
    now := time.Now(io)
    pg := c.pool_lock.Lock(io.NoCancel()) else {
        Panic("http.Client: a NoCancel lock was cancelled")
    }
    g0 := s.st.Lock(io.NoCancel()) else {
        Panic("http.Client: a NoCancel lock was cancelled")
    }
    has := g0.Ref().conn.IsSome()
    key := g0.Ref().key
    g0.Unlock()
    var allow_keep := has
    if allow_keep {
        total := c.PoolTotal()
        per_origin := c.PoolPerOrigin(total)
        if per_origin <= 0 {
            allow_keep = false
        } else if per_origin < total {
            n := c.LoadedSlotCount()
            var same_idle := 0
            for i in 0..n {
                sj := c.PoolSlotAt(i)
                if raw.Same(raw.Of(sj), raw.Of(s)) || sj.busy.Load() != 0 {
                    continue
                }
                var gj := sj.st.Lock(io.NoCancel()) else {
                    Panic("http.Client: a NoCancel lock was cancelled")
                }
                stj := gj.Mut()
                if stj.conn.IsSome() {
                    var stale := true
                    if t := stj.since {
                        stale = now.Since(t).Nanos() >= c.limits.idle.Nanos()
                    }
                    if stale {
                        DropConn(Replace(mut stj.conn, none))
                    } else if OriginEq(&stj.key, &key) {
                        same_idle += 1
                    }
                }
                gj.Unlock()
            }
            if same_idle >= per_origin {
                allow_keep = false
            }
        }
    }
    out: ?net.Conn
    {
        var g1 := s.st.Lock(io.NoCancel()) else {
            Panic("http.Client: a NoCancel lock was cancelled")
        }
        defer g1.Unlock()
        st1 := g1.Mut()
        kept := allow_keep && st1.conn.IsSome()
        if kept {
            st1.since = some(now)
        }
        out = if kept { none } else { Replace(mut st1.conn, none) }
    }
    s.busy.Store(0)
    pg.Unlock()
    return out
}
