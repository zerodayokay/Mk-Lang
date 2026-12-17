// Why: concurrent servers need bounded connection reuse, idle/lifetime eviction,
// periodic health checks, and automatic discard of tainted or mid-transaction
// connections without holding global locks across network I/O.
//
// What: PoolStats, linear Pool (New, NewUrl, Acquire, TryAcquire, Stats, Close),
// and linear PooledConn (Conn, Release, Discard).
//
// How: Pool allocates max_conns independent slots on &Heap, each holding a
// lock-free claimed flag and its own Mutex[HeapList[IdleConn]] (0 or 1 Conn).
// sync.Semaphore bounds total active + dialing tasks to max_conns; each slot's
// Conn stays in place while leased via Guard, so Acquire/Release/Discard incur
// zero cross-slot lock contention, zero heap reallocations, and zero unsafe.

import std.atomic
import std.sync
import std.time

/// Point-in-time pool telemetry returned by Pool.Stats.
export struct PoolStats {
    export max_conns: int
    export idle_conns: int
    export active_conns: int
    export total_created: u64
    export total_closed: u64
    export closed: bool
}

// OwnedPoolConfig stores heap-owned copies of all PoolConfig strings so Pool
// borrows only &Heap and never depends on the caller's Config or Arena lifetime.
linear struct OwnedPoolConfig {
    host: HeapText
    port: u16
    user: HeapText
    password: HeapText
    database: HeapText
    app_name: HeapText
    has_app_name: bool
    ssl_mode: SslMode
    ca_pem: HeapText
    has_ca_pem: bool
    connect_timeout: time.Duration
    limits: Limits
    max_conns: int
    min_idle: int
    idle_timeout: time.Duration
    max_lifetime: time.Duration
    health_check_interval: time.Duration
}

OwnedPoolConfig.From(a: &Alloc, cfg: &PoolConfig): OutOfMemory!OwnedPoolConfig {
    var host := HeapText.New(a)
    onerr host.Free(a)
    try host.Push(a, EffectiveHost(cfg.conn.host))

    var user := HeapText.New(a)
    onerr user.Free(a)
    try user.Push(a, cfg.conn.user)

    var password := HeapText.New(a)
    onerr password.Free(a)
    try password.Push(a, cfg.conn.password)

    var database := HeapText.New(a)
    onerr database.Free(a)
    try database.Push(a, EffectiveDatabase(cfg.conn.database, cfg.conn.user))

    var app_name := HeapText.New(a)
    onerr app_name.Free(a)
    var has_app_name := false
    if app := cfg.conn.app_name {
        try app_name.Push(a, app)
        has_app_name = true
    }

    var ca_pem := HeapText.New(a)
    onerr ca_pem.Free(a)
    var has_ca_pem := false
    if pem := cfg.conn.ca_pem {
        try ca_pem.Push(a, pem)
        has_ca_pem = true
    }

    max_conns := if cfg.max_conns > 0 { cfg.max_conns } else { 16 }
    var min_idle := if cfg.min_idle > 0 { cfg.min_idle } else { 0 }
    if min_idle > max_conns {
        min_idle = max_conns
    }
    idle_timeout := if cfg.idle_timeout.Nanos() > 0 { cfg.idle_timeout } else { time.Minutes(5) }
    max_lifetime := if cfg.max_lifetime.Nanos() > 0 { cfg.max_lifetime } else { time.Minutes(30) }
    hc := if cfg.health_check_interval.Nanos() > 0 { cfg.health_check_interval } else { time.Seconds(30) }

    return OwnedPoolConfig(
        host,
        port: EffectivePort(cfg.conn.port),
        user,
        password,
        database,
        app_name,
        has_app_name,
        ssl_mode: cfg.conn.ssl_mode,
        ca_pem,
        has_ca_pem,
        connect_timeout: EffectiveTimeout(cfg.conn.connect_timeout),
        limits: ResolveLimits(cfg.conn.limits),
        max_conns,
        min_idle,
        idle_timeout,
        max_lifetime,
        health_check_interval: hc,
    )
}

OwnedPoolConfig.ToConfig(&self): Config from self {
    return Config(
        host: self.host.Str(),
        port: self.port,
        user: self.user.Str(),
        password: self.password.Str(),
        database: self.database.Str(),
        app_name: if self.has_app_name { some(self.app_name.Str()) } else { none },
        ssl_mode: self.ssl_mode,
        ca_pem: if self.has_ca_pem { some(self.ca_pem.Str()) } else { none },
        connect_timeout: self.connect_timeout,
        limits: self.limits,
    )
}

OwnedPoolConfig.Free(self, a: &Alloc) {
    OwnedPoolConfig(host, user, password, database, app_name, ca_pem, ..) := self
    host.Free(a)
    user.Free(a)
    password.Free(a)
    database.Free(a)
    app_name.Free(a)
    ca_pem.Free(a)
}

// IdleConn holds one live Conn with its creation and last-use monotonic instants.
linear view struct IdleConn {
    conn: Conn
    created_at: time.Instant
    last_used_at: time.Instant
}

// PoolSlot owns one fixed connection slot inside Pool.
linear mut view struct PoolSlot {
    claimed: atomic.AtomicBool
    has_conn: atomic.AtomicBool
    mu: Mutex[HeapList[IdleConn]]
}

PoolSlot.New(a: &Alloc): OutOfMemory!PoolSlot {
    var box := HeapList[IdleConn].New(a)
    onerr box.FreeEmpty(a)
    try box.Reserve(a, 1)
    return PoolSlot(
        claimed: atomic.AtomicBool.New(false),
        has_conn: atomic.AtomicBool.New(false),
        mu: Mutex[HeapList[IdleConn]].New(box),
    )
}

PoolSlot.Close(self, a: &Alloc, io: Io) {
    PoolSlot(mu, ..) := self
    var box := mu.Into()
    for box.Len() > 0 {
        if ic := box.Pop() {
            IdleConn(conn, ..) := ic
            conn.Close(io)
        }
    }
    box.FreeEmpty(a)
}

PoolSlot.Abandon(self, a: &Alloc) {
    PoolSlot(mu, ..) := self
    var box := mu.Into()
    for box.Len() > 0 {
        if ic := box.Pop() {
            IdleConn(conn, ..) := ic
            conn.Abandon()
        }
    }
    box.FreeEmpty(a)
}

AbandonSlots(slots: HeapList[PoolSlot], a: &Alloc) {
    var s := slots
    for s.Len() > 0 {
        if sl := s.Pop() {
            sl.Abandon(a)
        }
    }
    s.FreeEmpty(a)
}

CloseSlots(slots: HeapList[PoolSlot], a: &Alloc, io: Io) {
    var s := slots
    for s.Len() > 0 {
        if sl := s.Pop() {
            sl.Close(a, io)
        }
    }
    s.FreeEmpty(a)
}

/// A concurrent, Send + Share PostgreSQL connection pool. Linear: end with Close.
export linear mut view struct Pool {
    heap: &Heap
    cfg: OwnedPoolConfig
    sem: sync.Semaphore
    slots: HeapList[PoolSlot]
    active_conns: atomic.AtomicInt
    total_created: atomic.AtomicInt
    total_closed: atomic.AtomicInt
    closed: atomic.AtomicBool
}

/// A connection leased from a Pool. Linear: return with Release or drop with Discard.
export linear view struct PooledConn {
    pool: &Pool
    slot: int
    guard: Guard[HeapList[IdleConn]]
}

/// Creates a new PostgreSQL connection pool and pre-warms cfg.min_idle connections.
export Pool.New(h: &Heap, a: &Arena, io: Io, cfg: &PoolConfig): Error!Pool from h {
    alloc := h.Alloc()
    owned := try OwnedPoolConfig.From(alloc, cfg)
    onerr owned.Free(alloc)

    max_conns := owned.max_conns
    var slots := HeapList[PoolSlot].New(alloc)
    onerr AbandonSlots(slots, alloc)
    try slots.Reserve(alloc, max_conns)

    var created: i64 = 0
    c_cfg := owned.ToConfig()
    for i in 0..max_conns {
        var sl := try PoolSlot.New(alloc)
        onerr sl.Abandon(alloc)
        if i < owned.min_idle {
            c := try Conn.Connect(h, a, io, &c_cfg)
            now := time.Now(io)
            var g := sl.mu.Lock(io.NoCancel()) else {
                c.Abandon()
                fail Closed
            }
            ic := IdleConn(conn: c, created_at: now, last_used_at: now)
            g.Mut().Push(alloc, ic) else {
                g.Unlock()
                IdleConn(conn: bad, ..) := ic
                bad.Abandon()
                fail OutOfMemory
            }
            g.Unlock()
            sl.has_conn.Store(true)
            created += 1
        }
        slots.Push(alloc, sl) else {
            sl.Abandon(alloc)
            fail OutOfMemory
        }
    }

    return Pool(
        heap: h,
        cfg: owned,
        sem: sync.Semaphore.New(max_conns),
        slots,
        active_conns: atomic.AtomicInt.New(0),
        total_created: atomic.AtomicInt.New(created),
        total_closed: atomic.AtomicInt.New(0),
        closed: atomic.AtomicBool.New(false),
    )
}

/// Parses url_str and creates a Pool with DefaultPoolConfig settings.
export Pool.NewUrl(h: &Heap, a: &Arena, io: Io, url_str: str): Error!Pool from h {
    var scratch := try a.Sub()
    defer scratch.Free()
    cfg := try ParseUrl(&scratch, url_str)
    pcfg := DefaultPoolConfig(cfg)
    return try Pool.New(h, &scratch, io, &pcfg)
}

// ClaimSlot acquires an unclaimed slot index, preferring warm (has_conn) slots first.
Pool.ClaimSlot(&self): int {
    items := self.slots.Items()
    n := items.Len()
    // Pass 1 (LIFO scan from top): prefer warm slots with an established Conn.
    var i := n - 1
    for i >= 0 {
        if items[i].has_conn.Load() && !items[i].claimed.Swap(true) {
            return i
        }
        i -= 1
    }
    // Pass 2: claim any free slot.
    for j in 0..n {
        if !items[j].claimed.Swap(true) {
            return j
        }
    }
    Panic("pg.Pool: semaphore permit held with no free slot")
    return 0
}

/// Waits for an available slot (bounded by max_conns) and returns a healthy PooledConn.
export Pool.Acquire(&self, a: &Arena, io: Io): Error!PooledConn from self *self into self {
    if self.closed.Load() {
        fail PoolClosed
    }
    try self.sem.Acquire(io, 1)
    return try self.AcquireWithPermit(a, io)
}

/// Immediately acquires a PooledConn if capacity is available, else fails with PoolExhausted.
export Pool.TryAcquire(&self, a: &Arena, io: Io): Error!PooledConn from self *self into self {
    if self.closed.Load() {
        fail PoolClosed
    }
    if !self.sem.TryAcquire(1) {
        fail PoolExhausted
    }
    return try self.AcquireWithPermit(a, io)
}

// AcquireWithPermit assumes 1 semaphore permit is held and releases it on any error.
Pool.AcquireWithPermit(&self, a: &Arena, io: Io): Error!PooledConn from self *self into self {
    if self.closed.Load() {
        self.sem.Release(1)
        fail PoolClosed
    }
    slot_idx := self.ClaimSlot()
    sl := &self.slots.Items()[slot_idx]
    var g := sl.mu.Lock(io) else e {
        sl.claimed.Store(false)
        self.sem.Release(1)
        fail e
    }

    // Validate existing idle connection if present.
    var need_dial := true
    if g.Ref().Len() > 0 {
        now := time.Now(io)
        var keep := true
        {
            ic := mut g.Mut().ItemsMut()[0]
            expired := now.Since(ic.created_at).Nanos() >= self.cfg.max_lifetime.Nanos() || now.Since(ic.last_used_at).Nanos() >= self.cfg.idle_timeout.Nanos()
            dirty := ic.conn.IsTainted() || ic.conn.TxStatus() != b'I'
            if expired || dirty {
                keep = false
            } else if now.Since(ic.last_used_at).Nanos() >= self.cfg.health_check_interval.Nanos() {
                ic.conn.Ping(io) else {
                    keep = false
                }
                if keep {
                    ic.last_used_at = time.Now(io)
                }
            }
        }
        if keep {
            need_dial = false
        } else {
            if old := g.Mut().Pop() {
                IdleConn(conn: bad, ..) := old
                if bad.IsTainted() {
                    bad.Abandon()
                } else {
                    bad.Close(io.NoCancel())
                }
                _ = self.total_closed.Add(1)
            }
            sl.has_conn.Store(false)
        }
    }

    if need_dial {
        c_cfg := self.cfg.ToConfig()
        c := Conn.Connect(self.heap, a, io, &c_cfg) else e {
            g.Unlock()
            sl.claimed.Store(false)
            self.sem.Release(1)
            fail e
        }
        now := time.Now(io)
        ic := IdleConn(conn: c, created_at: now, last_used_at: now)
        g.Mut().Push(self.heap.Alloc(), ic) else {
            IdleConn(conn: bad, ..) := ic
            bad.Abandon()
            g.Unlock()
            sl.claimed.Store(false)
            self.sem.Release(1)
            fail OutOfMemory
        }
        sl.has_conn.Store(true)
        _ = self.total_created.Add(1)
    }

    _ = self.active_conns.Add(1)
    return PooledConn(pool: self, slot: slot_idx, guard: g)
}

/// Returns a mutable reference to the underlying PostgreSQL Conn.
export PooledConn.Conn(mut self): mut Conn from self {
    return mut self.guard.Mut().ItemsMut()[0].conn
}

/// Returns the connection to the pool (or closes and drops it if tainted,
/// mid-transaction, past max_lifetime, or if the pool is closing).
export PooledConn.Release(self, io: Io) {
    PooledConn(pool, slot, guard) := self
    var g := guard
    sl := &pool.slots.Items()[slot]
    now := time.Now(io.NoCancel())
    var drop_conn := false
    var is_dirty := false
    if g.Ref().Len() > 0 {
        ic := mut g.Mut().ItemsMut()[0]
        is_dirty = ic.conn.IsTainted() || ic.conn.TxStatus() != b'I'
        expired := now.Since(ic.created_at).Nanos() >= pool.cfg.max_lifetime.Nanos()
        if is_dirty || expired || pool.closed.Load() {
            drop_conn = true
        } else {
            ic.conn.wire.ShrinkIfOversized(pool.heap.Alloc())
            ic.last_used_at = now
        }
    }
    if drop_conn {
        if old := g.Mut().Pop() {
            IdleConn(conn: bad, ..) := old
            if is_dirty {
                bad.Abandon()
            } else {
                bad.Close(io.NoCancel())
            }
            _ = pool.total_closed.Add(1)
        }
        sl.has_conn.Store(false)
    }
    g.Unlock()
    sl.claimed.Store(false)
    _ = pool.active_conns.Add(-1)
    pool.sem.Release(1)
}

/// Immediately abandons the leased connection, updates pool stats, and releases its slot.
/// Requires no Io and works cleanly inside `defer` / `onerr`.
export PooledConn.Discard(self) {
    PooledConn(pool, slot, guard) := self
    var g := guard
    sl := &pool.slots.Items()[slot]
    if old := g.Mut().Pop() {
        IdleConn(conn: bad, ..) := old
        bad.Abandon()
        _ = pool.total_closed.Add(1)
    }
    sl.has_conn.Store(false)
    g.Unlock()
    sl.claimed.Store(false)
    _ = pool.active_conns.Add(-1)
    pool.sem.Release(1)
}

/// Returns current pool counts and lifetime counters.
export Pool.Stats(&self, io: Io): PoolStats {
    _ = io
    items := self.slots.Items()
    var idle_n := 0
    for i in 0..items.Len() {
        if items[i].has_conn.Load() && !items[i].claimed.Load() {
            idle_n += 1
        }
    }
    return PoolStats(
        max_conns: self.cfg.max_conns,
        idle_conns: idle_n,
        active_conns: int(self.active_conns.Load()),
        total_created: Trunc[u64](self.total_created.Load()),
        total_closed: Trunc[u64](self.total_closed.Load()),
        closed: self.closed.Load(),
    )
}

/// Gracefully closes every idle connection and frees all pool heap resources.
export Pool.Close(self, io: Io) {
    self.closed.Store(true)
    Pool(heap, cfg, sem, slots, ..) := self
    _ = sem
    alloc := heap.Alloc()
    CloseSlots(slots, alloc, io)
    cfg.Free(alloc)
}
