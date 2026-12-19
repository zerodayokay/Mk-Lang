// Why: concurrent servers need bounded connection reuse across tasks without
// leaking sockets, handing out tainted connections, dialing under a global
// lock, or entangling PooledConn loans with Pool ownership.
//
// What: PoolStats, linear mut view Pool (New, Acquire, TryAcquire, Stats,
// Close), linear view PooledConn (Client, Release, Discard).
//
// How: Pool owns a fixed-size HeapList of max_conns Slots (never reallocated)
// and a deep heap copy of its PoolConfig strings (OwnedConfig) so Pool borrows
// only &Heap (Send + Share). Concurrency is bounded by std.sync.Semaphore; each
// slot has an atomic state (Empty/Idle/InUse) plus its own Mutex[SlotData] so
// Acquire claims an idle LIFO slot in one atomic CAS + uncontended Lock,
// PooledConn holds the slot's Guard[SlotData] (zero client moves on release),
// and Discard(self) needs no Io and no pool lock.

import std.atomic
import std.sync
import std.time

const SlotEmpty: i64 = 0
const SlotIdle: i64 = 1
const SlotInUse: i64 = 2

/// Runtime snapshot of a Redis connection Pool's utilization and lifetime counters.
export struct PoolStats {
    export max_conns: int
    export in_use: int
    export idle: int
    export total_created: i64
    export total_reused: i64
    export total_discarded: i64
    export closed: bool
}

// StrSpan locates one UTF-8 slice inside OwnedConfig.buf.
struct StrSpan {
    off: int
    len: int
}

// OwnedConfig stores a heap-backed copy of PoolConfig so Pool holds no loan
// on any caller arena and stays Send + Share.
linear view struct OwnedConfig {
    buf: HeapList[u8]
    host: StrSpan
    unix_path: StrSpan
    username: StrSpan
    password: StrSpan
    client_name: StrSpan
    tls_server_name: StrSpan
    tls_ca_pem: StrSpan
    port: int
    db: int
    protocol: Protocol
    tls: bool
    tls_skip_verify: bool
    connect_timeout: time.Duration
    limits: Limits
    max_conns: int
    min_idle: int
    idle_timeout: time.Duration
    max_lifetime: time.Duration
    health_check_interval: time.Duration
}

PackStr(alloc: &Alloc, buf: mut HeapList[u8], s: str): OutOfMemory!StrSpan {
    off := buf.Len()
    len := s.Len()
    if len > 0 {
        try buf.Extend(alloc, s.AsBytes())
    }
    return StrSpan(off, len)
}

OwnedConfig.New(alloc: &Alloc, cfg: &PoolConfig): OutOfMemory!OwnedConfig {
    n := NormalizePoolConfig(cfg)
    var buf := HeapList[u8].New(alloc)
    onerr buf.Free(alloc)
    host := try PackStr(alloc, mut buf, n.conn.host)
    unix_path := try PackStr(alloc, mut buf, OptStrText(n.conn.unix_path))
    username := try PackStr(alloc, mut buf, OptStrText(n.conn.username))
    password := try PackStr(alloc, mut buf, OptStrText(n.conn.password))
    client_name := try PackStr(alloc, mut buf, OptStrText(n.conn.client_name))
    tls_server_name := try PackStr(alloc, mut buf, OptStrText(n.conn.tls_server_name))
    tls_ca_pem := try PackStr(alloc, mut buf, OptStrText(n.conn.tls_ca_pem))
    return OwnedConfig(
        buf,
        host,
        unix_path,
        username,
        password,
        client_name,
        tls_server_name,
        tls_ca_pem,
        port: n.conn.port,
        db: n.conn.db,
        protocol: n.conn.protocol,
        tls: n.conn.tls,
        tls_skip_verify: n.conn.tls_skip_verify,
        connect_timeout: n.conn.connect_timeout,
        limits: n.conn.limits,
        max_conns: n.max_conns,
        min_idle: n.min_idle,
        idle_timeout: n.idle_timeout,
        max_lifetime: n.max_lifetime,
        health_check_interval: n.health_check_interval,
    )
}

OwnedConfig.Free(self, alloc: &Alloc) {
    OwnedConfig(buf, ..) := self
    buf.Free(alloc)
}

OwnedConfig.SpanStr(&self, sp: StrSpan): str from self {
    if sp.len <= 0 {
        return ""
    }
    return str.From(self.buf.Items()[sp.off..sp.off + sp.len]).Must()
}

OwnedConfig.SpanOpt(&self, sp: StrSpan): ?str from self {
    if sp.len <= 0 {
        return none
    }
    return some(self.SpanStr(sp))
}

OwnedConfig.AsConnConfig(&self): Config from self {
    return Config(
        host: self.SpanStr(self.host),
        port: self.port,
        unix_path: self.SpanOpt(self.unix_path),
        username: self.SpanOpt(self.username),
        password: self.SpanOpt(self.password),
        db: self.db,
        client_name: self.SpanOpt(self.client_name),
        protocol: self.protocol,
        tls: self.tls,
        tls_server_name: self.SpanOpt(self.tls_server_name),
        tls_ca_pem: self.SpanOpt(self.tls_ca_pem),
        tls_skip_verify: self.tls_skip_verify,
        connect_timeout: self.connect_timeout,
        limits: self.limits,
    )
}

// SlotData holds one slot's optional Redis Client and timestamps.
linear view struct SlotData {
    client: ?Client
    created_at: time.Instant
    last_used_at: time.Instant
}

// PoolSlot pairs an atomic availability state with a per-slot Mutex.
linear mut view struct PoolSlot {
    state: atomic.AtomicInt
    mu: Mutex[SlotData]
}

// AbandonSlotData releases any live Client inside d.
AbandonSlotData(d: SlotData) {
    SlotData(client, ..) := d
    if cl := client {
        cl.Abandon()
    }
}

// CloseClientGraceful closes healthy clients cleanly (Client.Close bounds
// close_notify at 2s) and immediately abandons dirty/broken clients.
CloseClientGraceful(cl: Client, io: Io) {
    if cl.IsDirty() {
        cl.Abandon()
    } else {
        cl.Close(io)
    }
}

// CloseSlotData gracefully closes any live healthy Client inside d.
CloseSlotData(d: SlotData, io: Io) {
    SlotData(client, ..) := d
    if cl := client {
        CloseClientGraceful(cl, io)
    }
}

// TakeClient swaps out the client inside self, returning the previous value.
SlotData.TakeClient(mut self): ?Client {
    empty: ?Client = none
    return Replace(mut self.client, empty)
}

// AbandonSlots frees a HeapList of PoolSlots on error paths.
AbandonSlots(slots: HeapList[PoolSlot], alloc: &Alloc) {
    var s := slots
    for slot := s.Pop() {
        PoolSlot(mu, ..) := slot
        AbandonSlotData(mu.Into())
    }
    s.FreeEmpty(alloc)
}

/// A bounded, concurrent Redis connection pool supporting LIFO idle reuse,
/// idle/lifetime expiry, periodic PING health checks, and automatic taint
/// eviction. Linear, Send, and Share: tasks share &Pool across scopes.
export linear mut view struct Pool {
    heap: &Heap
    cfg: OwnedConfig
    sem: sync.Semaphore
    slots: HeapList[PoolSlot]
    last_idle: atomic.AtomicInt
    in_use: atomic.AtomicInt
    idle_count: atomic.AtomicInt
    total_created: atomic.AtomicInt
    total_reused: atomic.AtomicInt
    total_discarded: atomic.AtomicInt
    closed: atomic.AtomicBool
}

/// A leased connection checked out from a Pool. Linear: return with Release(io)
/// or evict with Discard(). Borrows &Pool so Pool.Close cannot run while any
/// PooledConn is still checked out.
export linear view struct PooledConn {
    pool: &Pool
    slot: int
    guard: Guard[SlotData]
}

/// Creates a new bounded Redis connection pool on h. When cfg.min_idle > 0,
/// pre-warms that many connections before returning.
export Pool.New(h: &Heap, io: Io, cfg: &PoolConfig): Error!Pool from h {
    alloc := h.Alloc()
    owned := try OwnedConfig.New(alloc, cfg)
    onerr owned.Free(alloc)
    max_c := owned.max_conns
    var slots := try HeapList[PoolSlot].WithCapacity(alloc, max_c)
    onerr AbandonSlots(slots, alloc)

    var created: i64 = 0
    var idle_n: i64 = 0
    var scratch := try Arena.New(h)
    defer scratch.Free()
    conn_cfg := owned.AsConnConfig()

    for i in 0..max_c {
        if i < owned.min_idle {
            scratch.Reset()
            cl := try Connect(h, &scratch, io, &conn_cfg)
            now := time.Now(io)
            slot := PoolSlot(
                state: atomic.AtomicInt.New(SlotIdle),
                mu: Mutex[SlotData].New(SlotData(
                    client: some(cl),
                    created_at: now,
                    last_used_at: now,
                )),
            )
            slots.Push(alloc, slot) else e {
                PoolSlot(mu, ..) := slot
                AbandonSlotData(mu.Into())
                fail e
            }
            created += 1
            idle_n += 1
        } else {
            empty_cl: ?Client = none
            slot := PoolSlot(
                state: atomic.AtomicInt.New(SlotEmpty),
                mu: Mutex[SlotData].New(SlotData(
                    client: empty_cl,
                    created_at: Zero[time.Instant](),
                    last_used_at: Zero[time.Instant](),
                )),
            )
            slots.Push(alloc, slot) else e {
                PoolSlot(mu, ..) := slot
                AbandonSlotData(mu.Into())
                fail e
            }
        }
    }

    last := if idle_n > 0 { idle_n - 1 } else { -1 }
    return Pool(
        heap: h,
        cfg: owned,
        sem: sync.Semaphore.New(max_c),
        slots,
        last_idle: atomic.AtomicInt.New(last),
        in_use: atomic.AtomicInt.New(0),
        idle_count: atomic.AtomicInt.New(idle_n),
        total_created: atomic.AtomicInt.New(created),
        total_reused: atomic.AtomicInt.New(0),
        total_discarded: atomic.AtomicInt.New(0),
        closed: atomic.AtomicBool.New(false),
    )
}

// TryClaimSlot locks slot idx if its atomic state equals want_state, marking it
// SlotInUse and returning its Guard. Since Semaphore bounds total active claims
// to max_conns and each slot's Mutex serializes state transitions on that slot,
// acquiring the per-slot Mutex before checking state guarantees race-free claims.
Pool.TryClaimSlot(&self, io: Io, idx: int, want_state: i64): ?Guard[SlotData] from self {
    slot := &self.slots.Items()[idx]
    if slot.state.Load() != want_state {
        return none
    }
    var g := slot.mu.Lock(io.NoCancel()) else return none
    if slot.state.Load() != want_state {
        g.Unlock()
        return none
    }
    slot.state.Store(SlotInUse)
    if want_state == SlotIdle {
        _ = self.idle_count.Add(-1)
    }
    return some(g)
}

// ClaimSlot claims an idle slot (LIFO hint first, then scan) or an empty slot.
// Bounded against rare ABA races while caller holds 1 semaphore permit.
Pool.ClaimSlot(&self, io: Io): ?(idx: int, guard: Guard[SlotData], was_idle: bool) from self {
    n := self.slots.Len()
    // 1. Hot LIFO idle hint
    hint := int(self.last_idle.Load())
    if hint >= 0 && hint < n {
        if g := self.TryClaimSlot(io, hint, SlotIdle) {
            return some((idx: hint, guard: g, was_idle: true))
        }
    }
    // 2. Any other idle slot
    for i in 0..n {
        if g := self.TryClaimSlot(io, i, SlotIdle) {
            return some((idx: i, guard: g, was_idle: true))
        }
    }
    // 3. Bounded retry for any idle or empty slot (never an unguarded infinite loop).
    for attempt in 0..64 {
        for i in 0..n {
            if g := self.TryClaimSlot(io, i, SlotIdle) {
                return some((idx: i, guard: g, was_idle: true))
            }
        }
        for i in 0..n {
            if g := self.TryClaimSlot(io, i, SlotEmpty) {
                return some((idx: i, guard: g, was_idle: false))
            }
        }
        if attempt < 63 {
            io.NoCancel().Yield() else {}
        }
    }
    return none
}

// AcquireWithPermit validates or dials a connection in a claimed slot.
// Releases the semaphore permit on any error.
Pool.AcquireWithPermit(&self, io: Io): Error!PooledConn from self *self into self {
    if self.closed.Load() {
        self.sem.Release(1)
        fail PoolClosed
    }
    claim := self.ClaimSlot(io) else {
        self.sem.Release(1)
        fail PoolExhausted
    }
    (idx, guard, was_idle) := claim
    var g := guard
    slot := &self.slots.Items()[idx]

    if was_idle {
        now := time.Now(io)
        created_at := g.Ref().created_at
        last_used_at := g.Ref().last_used_at
        too_old := now.Since(created_at).Nanos() >= self.cfg.max_lifetime.Nanos()
        too_idle := now.Since(last_used_at).Nanos() >= self.cfg.idle_timeout.Nanos()
        var dirty := false
        if cl := &g.Ref().client {
            dirty = cl.IsDirty()
        } else {
            dirty = true
        }
        var healthy := !dirty && !too_old && !too_idle
        if healthy {
            need_ping := self.cfg.health_check_interval.Nanos() > 0 && now.Since(last_used_at).Nanos() >= self.cfg.health_check_interval.Nanos()
            if need_ping {
                if cl := mut g.Mut().client {
                    cl.Ping(io) else {
                        healthy = false
                    }
                } else {
                    healthy = false
                }
            }
        }
        if healthy {
            _ = self.in_use.Add(1)
            _ = self.total_reused.Add(1)
            return PooledConn(pool: self, slot: idx, guard: g)
        }
        // Evict stale/dirty/unhealthy client (graceful bounded Close for healthy expired conns).
        if old := g.Mut().TakeClient() {
            CloseClientGraceful(old, io)
            _ = self.total_discarded.Add(1)
        }
    }

    // Dial a fresh client into this claimed slot (no pool-wide lock held!).
    var scratch := Arena.New(self.heap) else e {
        slot.state.Store(SlotEmpty)
        g.Unlock()
        self.sem.Release(1)
        fail e
    }
    defer scratch.Free()
    conn_cfg := self.cfg.AsConnConfig()
    cl := Connect(self.heap, &scratch, io, &conn_cfg) else e {
        slot.state.Store(SlotEmpty)
        g.Unlock()
        self.sem.Release(1)
        fail e
    }
    if self.closed.Load() {
        cl.Close(io.NoCancel())
        slot.state.Store(SlotEmpty)
        g.Unlock()
        self.sem.Release(1)
        fail PoolClosed
    }
    now := time.Now(io)
    AbandonSlotData(Replace(
        g.Mut(),
        SlotData(client: some(cl), created_at: now, last_used_at: now),
    ))
    _ = self.in_use.Add(1)
    _ = self.total_created.Add(1)
    return PooledConn(pool: self, slot: idx, guard: g)
}

/// Checks out a healthy Redis connection from the pool, waiting if max_conns
/// are already in use. Respects scope cancellation and deadlines.
export Pool.Acquire(&self, io: Io): Error!PooledConn from self *self into self {
    if self.closed.Load() {
        fail PoolClosed
    }
    try self.sem.Acquire(io, 1)
    return try self.AcquireWithPermit(io)
}

/// Non-blocking Acquire: immediately fails with PoolExhausted if all max_conns
/// permits are currently checked out.
export Pool.TryAcquire(&self, io: Io): Error!PooledConn from self *self into self {
    if self.closed.Load() {
        fail PoolClosed
    }
    if !self.sem.TryAcquire(1) {
        fail PoolExhausted
    }
    return try self.AcquireWithPermit(io)
}

/// Returns a point-in-time statistics snapshot for the pool.
export Pool.Stats(&self, io: Io): PoolStats {
    _ = io
    return PoolStats(
        max_conns: self.cfg.max_conns,
        in_use: int(self.in_use.Load()),
        idle: int(self.idle_count.Load()),
        total_created: self.total_created.Load(),
        total_reused: self.total_reused.Load(),
        total_discarded: self.total_discarded.Load(),
        closed: self.closed.Load(),
    )
}

/// Gracefully closes all idle connections and releases the pool's heap state.
export Pool.Close(self, io: Io) {
    Pool(heap, cfg, slots, closed, ..) := self
    closed.Store(true)
    q := io.NoCancel()
    var s := slots
    for slot := s.Pop() {
        PoolSlot(mu, ..) := slot
        CloseSlotData(mu.Into(), q)
    }
    alloc := heap.Alloc()
    s.FreeEmpty(alloc)
    cfg.Free(alloc)
}

/// Returns mutable access to the underlying Redis Client while checked out.
export PooledConn.Client(mut self): mut Client from self {
    if cl := mut self.guard.Mut().client {
        return cl
    }
    Panic("redis.PooledConn: checked-out slot holds no client")
}

/// Returns the connection to the pool for reuse, or automatically discards it
/// if it is dirty, past max_lifetime, or the pool is closed. If the caller
/// switched logical databases via SelectDb, restores the pool's configured db.
export PooledConn.Release(self, io: Io) {
    PooledConn(pool, slot, guard) := self
    var g := guard
    s := &pool.slots.Items()[slot]
    now := time.Now(io)
    expired := now.Since(g.Ref().created_at).Nanos() >= pool.cfg.max_lifetime.Nanos()
    var dirty := false
    var wrong_db := false
    if cl := &g.Ref().client {
        dirty = cl.IsDirty()
        wrong_db = cl.Db() != pool.cfg.db
    } else {
        dirty = true
    }
    if !dirty && !expired && !pool.closed.Load() && wrong_db {
        if cl := mut g.Mut().client {
            reset_timeout := if pool.cfg.connect_timeout.Nanos() > 0 && pool.cfg.connect_timeout.Nanos() < time.Seconds(5).Nanos() {
                pool.cfg.connect_timeout
            } else {
                time.Seconds(5)
            }
            q := io.NoCancel()
            scope rs := q.Scope() {
                rs.CancelAfter(reset_timeout)
                cl.SelectDb(q, pool.cfg.db) else {
                    dirty = true
                }
            }
        }
    }
    if !dirty && !expired && !pool.closed.Load() {
        if cl := mut g.Mut().client {
            cl.ShrinkIdleBuffers()
            // A large unread suffix cannot be discarded in place. Also
            // retire the connection if a shrinking resize was refused.
            dirty = cl.rx.buf.Cap() > MaxIdleBufCap || cl.tx.Cap() > MaxIdleBufCap
        }
    }
    if dirty || expired || pool.closed.Load() {
        if old := g.Mut().TakeClient() {
            if dirty {
                old.Abandon()
            } else {
                CloseClientGraceful(old, io)
            }
        }
        s.state.Store(SlotEmpty)
        g.Unlock()
        _ = pool.in_use.Add(-1)
        _ = pool.total_discarded.Add(1)
        pool.sem.Release(1)
        return
    }
    g.Mut().last_used_at = now
    s.state.Store(SlotIdle)
    pool.last_idle.Store(i64(slot))
    _ = pool.idle_count.Add(1)
    g.Unlock()
    _ = pool.in_use.Add(-1)
    pool.sem.Release(1)
}

/// Evicts and abandons this connection without returning it to the pool.
/// Never blocks, takes no Io, and releases the pool permit immediately.
export PooledConn.Discard(self) {
    PooledConn(pool, slot, guard) := self
    var g := guard
    s := &pool.slots.Items()[slot]
    if old := g.Mut().TakeClient() {
        old.Abandon()
    }
    s.state.Store(SlotEmpty)
    g.Unlock()
    _ = pool.in_use.Add(-1)
    _ = pool.total_discarded.Add(1)
    pool.sem.Release(1)
}
