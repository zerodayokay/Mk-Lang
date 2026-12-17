// Why: concurrent services need bounded connection reuse without leaking open
// sockets, stalling callers on pool exhaustion, or paying an extra SQL
// round-trip to reset session state on checkout.
//
// What: Pool (linear mut view struct), PooledConn (linear view struct),
// PoolStats, Pool.Open, Pool.Acquire, Pool.TryAcquire, Pool.Stats, Pool.Close,
// PooledConn.Conn, PooledConn.Release, and PooledConn.Discard.
//
// How: pure zero-unsafe Mk with fixed-capacity PoolSlots (atomic claimed +
// has_conn + Mutex[?Conn]) bounded by a counting sync.Semaphore and a LIFO
// last_idle hint. PooledConn holds only `&Pool`, `slot: int`, and the slot's
// Guard, so Release stamps TDS StatusResetConnection (0x08) with zero heap
// allocation and Discard(self) requires no Io and no pool-wide lock.

import std.atomic
import std.sync
import std.time

// Heap-owned copy of PoolConfig strings so Pool outlives caller arenas cleanly.
linear struct OwnedPoolConfig {
    host: HeapText
    port: u16
    instance: HeapText
    pipe_name: HeapText
    transport: TransportKind
    auth: AuthMode
    domain: HeapText
    user: HeapText
    password: HeapText
    database: HeapText
    app_name: HeapText
    encrypt: EncryptMode
    encrypt_explicit: bool
    trust_server_certificate: bool
    ca_pem: HeapText
    packet_size: u16
    read_only_intent: bool
    connect_timeout: time.Duration
    limits: Limits
    max_conns: int
    min_idle: int
    idle_timeout: time.Duration
    max_lifetime: time.Duration
    health_check_interval: time.Duration
}

MakeHeapText(alloc: &Alloc, s: str): OutOfMemory!HeapText {
    var t := HeapText.New(alloc)
    t.Set(alloc, s) else e {
        t.Free(alloc)
        fail e
    }
    return t
}

OwnedPoolConfig.New(alloc: &Alloc, cfg: &PoolConfig): OutOfMemory!OwnedPoolConfig {
    c := &cfg.conn
    host := try MakeHeapText(alloc, c.host)
    onerr host.Free(alloc)
    instance := try MakeHeapText(alloc, c.instance)
    onerr instance.Free(alloc)
    pipe_name := try MakeHeapText(alloc, c.pipe_name)
    onerr pipe_name.Free(alloc)
    domain := try MakeHeapText(alloc, c.domain)
    onerr domain.Free(alloc)
    user := try MakeHeapText(alloc, c.user)
    onerr user.Free(alloc)
    password := try MakeHeapText(alloc, c.password)
    onerr password.Free(alloc)
    database := try MakeHeapText(alloc, c.database)
    onerr database.Free(alloc)
    app_name := try MakeHeapText(alloc, c.app_name)
    onerr app_name.Free(alloc)
    ca_pem := try MakeHeapText(alloc, c.ca_pem)

    max_conns := if cfg.max_conns > 0 { cfg.max_conns } else { 16 }
    min_idle := if cfg.min_idle < 0 { 0 } else if cfg.min_idle > max_conns { max_conns } else { cfg.min_idle }
    return OwnedPoolConfig(
        host,
        port: c.port,
        instance,
        pipe_name,
        transport: c.transport,
        auth: c.auth,
        domain,
        user,
        password,
        database,
        app_name,
        encrypt: c.encrypt,
        encrypt_explicit: c.encrypt_explicit,
        trust_server_certificate: c.trust_server_certificate,
        ca_pem,
        packet_size: c.packet_size,
        read_only_intent: c.read_only_intent,
        connect_timeout: c.connect_timeout,
        limits: EffectiveLimits(c.limits),
        max_conns,
        min_idle,
        idle_timeout: cfg.idle_timeout,
        max_lifetime: cfg.max_lifetime,
        health_check_interval: cfg.health_check_interval,
    )
}

OwnedPoolConfig.AsConnConfig(&self): Config from self {
    return Config(
        host: self.host.Str(),
        port: self.port,
        instance: self.instance.Str(),
        pipe_name: self.pipe_name.Str(),
        transport: self.transport,
        auth: self.auth,
        domain: self.domain.Str(),
        user: self.user.Str(),
        password: self.password.Str(),
        database: self.database.Str(),
        app_name: self.app_name.Str(),
        encrypt: self.encrypt,
        trust_server_certificate: self.trust_server_certificate,
        ca_pem: self.ca_pem.Str(),
        packet_size: self.packet_size,
        read_only_intent: self.read_only_intent,
        connect_timeout: self.connect_timeout,
        limits: self.limits,
        encrypt_explicit: self.encrypt_explicit,
    )
}

OwnedPoolConfig.Free(self, alloc: &Alloc) {
    OwnedPoolConfig(
        host,
        instance,
        pipe_name,
        domain,
        user,
        password,
        database,
        app_name,
        ca_pem,
        ..
    ) := self
    host.Free(alloc)
    instance.Free(alloc)
    pipe_name.Free(alloc)
    domain.Free(alloc)
    user.Free(alloc)
    password.Free(alloc)
    database.Free(alloc)
    app_name.Free(alloc)
    ca_pem.Free(alloc)
}

// Per-slot lock-free claim state paired with its own Mutex[?Conn].
linear mut view struct PoolSlot {
    claimed: atomic.AtomicBool
    has_conn: atomic.AtomicBool
    mu: Mutex[?Conn]
}

AbandonOptConn(c: ?Conn) {
    match c {
        some(conn) { conn.Abandon() }
        none {}
    }
}

// Gracefully closes healthy retired connections (bounded by 2s on a shielded
// scope) and immediately abandons broken ones without waiting on peer I/O.
RetireOptConn(c: ?Conn, io: Io) {
    match c {
        some(conn) {
            if conn.IsHealthy() {
                q := io.NoCancel()
                scope cs := q.Scope() {
                    cs.CancelAfter(time.Seconds(2))
                    conn.Close(q)
                }
            } else {
                conn.Abandon()
            }
        }
        none {}
    }
}

DropPoolSlot(sl: PoolSlot) {
    PoolSlot(mu, ..) := sl
    AbandonOptConn(mu.Into())
}

/// Snapshot of current pool utilization.
export struct PoolStats {
    export max_conns: int
    export idle_conns: int
    export in_use: int
    export closed: bool
}

/// Bounded concurrent SQL Server connection pool. Share `&Pool` across tasks;
/// end with Close once all checked-out PooledConn handles have been released.
export linear mut view struct Pool {
    heap: &Heap
    cfg: OwnedPoolConfig
    sem: sync.Semaphore
    slots: HeapList[PoolSlot]
    last_idle: atomic.AtomicInt
    in_use: atomic.AtomicInt
    closed: atomic.AtomicBool
}

/// A connection leased from a Pool. Linear: return with Release or Discard.
/// Borrows the Pool so the pool cannot be closed while a connection is leased.
export linear view struct PooledConn {
    pool: &Pool
    slot: int
    guard: Guard[?Conn]
}

/// Opens a new connection pool configured by cfg. If min_idle > 0, pre-warms
/// up to min_idle connections eagerly.
export Pool.Open(h: &Heap, a: &Arena, io: Io, cfg: &PoolConfig): Error!Pool from h {
    alloc := h.Alloc()
    owned := try OwnedPoolConfig.New(alloc, cfg)
    onerr owned.Free(alloc)

    max_c := owned.max_conns
    var slots := HeapList[PoolSlot].New(alloc)
    onerr slots.FreeEach(alloc, DropPoolSlot)
    try slots.Reserve(alloc, max_c)

    cc := owned.AsConnConfig()
    for i in 0..max_c {
        if i < owned.min_idle {
            c := try Connect(h, a, io, &cc)
            sl := PoolSlot(
                claimed: atomic.AtomicBool.New(false),
                has_conn: atomic.AtomicBool.New(true),
                mu: Mutex[?Conn].New(some(c)),
            )
            slots.Push(alloc, sl) else e {
                DropPoolSlot(sl)
                fail e
            }
        } else {
            empty_opt: ?Conn = none
            sl := PoolSlot(
                claimed: atomic.AtomicBool.New(false),
                has_conn: atomic.AtomicBool.New(false),
                mu: Mutex[?Conn].New(empty_opt),
            )
            slots.Push(alloc, sl) else e {
                DropPoolSlot(sl)
                fail e
            }
        }
    }

    last := if owned.min_idle > 0 { i64(owned.min_idle - 1) } else { -1 }
    return Pool(
        heap: h,
        cfg: owned,
        sem: sync.Semaphore.New(max_c),
        slots,
        last_idle: atomic.AtomicInt.New(last),
        in_use: atomic.AtomicInt.New(0),
        closed: atomic.AtomicBool.New(false),
    )
}

// Claims one unclaimed slot index (preferring LIFO warm slots before empty slots).
// Bounded against rare ABA scan races while caller holds a semaphore permit.
Pool.ClaimSlot(&self, io: Io): ?int {
    items := self.slots.Items()
    n := items.Len()
    hint := int(self.last_idle.Load())
    if hint >= 0 && hint < n && items[hint].has_conn.Load() && !items[hint].claimed.Swap(true) {
        return some(hint)
    }
    var i := n - 1
    for i >= 0 {
        if items[i].has_conn.Load() && !items[i].claimed.Swap(true) {
            return some(i)
        }
        i -= 1
    }
    for attempt in 0..64 {
        for j in 0..n {
            if !items[j].claimed.Swap(true) {
                return some(j)
            }
        }
        if attempt < 63 {
            io.NoCancel().Yield() else {}
        }
    }
    return none
}

// Checks whether an idle connection has exceeded idle_timeout or max_lifetime.
Pool.IsExpired(&self, c: &Conn, now: time.Instant): bool {
    if !c.IsHealthy() || c.in_tx || c.tx_desc != 0 {
        return true
    }
    if self.cfg.idle_timeout.Nanos() > 0 && now.Since(c.last_used_at).Nanos() > self.cfg.idle_timeout.Nanos() {
        return true
    }
    if self.cfg.max_lifetime.Nanos() > 0 && now.Since(c.created_at).Nanos() > self.cfg.max_lifetime.Nanos() {
        return true
    }
    return false
}

// Replaces slot contents with none, abandoning any previous Conn.
ClearSlot(slot_val: mut ?Conn) {
    AbandonOptConn(Replace(slot_val, none))
}

// Validates or dials a connection in a claimed slot while holding 1 permit.
Pool.AcquireWithPermit(&self, a: &Arena, io: Io): Error!PooledConn from self *self into self {
    if self.closed.Load() {
        self.sem.Release(1)
        fail PoolClosed
    }
    slot := self.ClaimSlot(io) else {
        self.sem.Release(1)
        fail PoolExhausted
    }
    sl := &self.slots.Items()[slot]
    var g := sl.mu.Lock(io.NoCancel()) else {
        sl.claimed.Store(false)
        self.sem.Release(1)
        fail PoolExhausted
    }

    now := time.Now(io)
    var need_dial := true
    match g.Mut() {
        some(c) {
            if !self.IsExpired(&c, now) {
                var healthy := true
                if self.cfg.health_check_interval.Nanos() > 0 && now.Since(c.last_used_at).Nanos() >= self.cfg.health_check_interval.Nanos() {
                    c.Ping(a, io) else {
                        healthy = false
                    }
                }
                if healthy {
                    need_dial = false
                }
            }
        }
        none {}
    }

    if need_dial {
        RetireOptConn(Replace(g.Mut(), none), io)
        sl.has_conn.Store(false)
        cc := self.cfg.AsConnConfig()
        fresh := Connect(self.heap, a, io, &cc) else e {
            g.Unlock()
            sl.claimed.Store(false)
            self.sem.Release(1)
            fail e
        }
        if self.closed.Load() {
            RetireOptConn(some(fresh), io)
            g.Unlock()
            sl.claimed.Store(false)
            self.sem.Release(1)
            fail PoolClosed
        }
        AbandonOptConn(Replace(g.Mut(), some(fresh)))
        sl.has_conn.Store(true)
    }

    _ = self.in_use.Add(1)
    return PooledConn(pool: self, slot, guard: g)
}

/// Acquires a healthy connection from the pool (reusing an idle connection
/// marked with TDS RESETCONNECTION or dialing a new one up to max_conns).
/// Propagates Canceled when io's scope is cancelled or expires while waiting.
export Pool.Acquire(&self, a: &Arena, io: Io): Error!PooledConn from self *self into self {
    if self.closed.Load() {
        fail PoolClosed
    }
    try self.sem.Acquire(io, 1)
    return try self.AcquireWithPermit(a, io)
}

/// Non-blocking Acquire: immediately fails with PoolExhausted if all max_conns
/// permits are currently checked out.
export Pool.TryAcquire(&self, a: &Arena, io: Io): Error!PooledConn from self *self into self {
    if self.closed.Load() {
        fail PoolClosed
    }
    if !self.sem.TryAcquire(1) {
        fail PoolExhausted
    }
    return try self.AcquireWithPermit(a, io)
}

/// Returns current pool statistics.
export Pool.Stats(&self, io: Io): PoolStats {
    _ = io
    items := self.slots.Items()
    var idle_count := 0
    for i in 0..items.Len() {
        if items[i].has_conn.Load() && !items[i].claimed.Load() {
            idle_count += 1
        }
    }
    return PoolStats(
        max_conns: self.cfg.max_conns,
        idle_conns: idle_count,
        in_use: int(self.in_use.Load()),
        closed: self.closed.Load(),
    )
}

/// Marks the pool closed, gracefully closes every healthy idle connection
/// (abandoning broken ones), and frees pool resources.
export Pool.Close(self, io: Io) {
    self.closed.Store(true)
    Pool(heap, cfg, slots, ..) := self
    alloc := heap.Alloc()
    var sl := slots
    for {
        item := sl.Pop() else break
        PoolSlot(mu, ..) := item
        RetireOptConn(mu.Into(), io)
    }
    sl.FreeEmpty(alloc)
    cfg.Free(alloc)
}

/// Returns a mutable reference to the leased Conn.
export PooledConn.Conn(mut self): mut Conn {
    match self.guard.Mut() {
        some(c) { return c }
        none { Panic("mssql.PooledConn: empty slot") }
    }
}

/// Returns the connection to the pool (marking TDS RESETCONNECTION for the
/// next command) if healthy and within max_lifetime; otherwise closes or abandons it.
export PooledConn.Release(self, io: Io) {
    PooledConn(pool, slot, guard) := self
    var g := guard
    sl := &pool.slots.Items()[slot]
    now := time.Now(io.NoCancel())
    var reusable := false
    match g.Mut() {
        some(c) {
            ok := !pool.closed.Load() && c.IsHealthy() && !c.in_tx && c.tx_desc == 0 && (pool.cfg.max_lifetime.Nanos() <= 0 || now.Since(c.created_at).Nanos() <= pool.cfg.max_lifetime.Nanos())
            if ok {
                c.reset_pending = true
                c.last_used_at = now
                reusable = true
            }
        }
        none {}
    }
    if reusable {
        sl.has_conn.Store(true)
        pool.last_idle.Store(i64(slot))
    } else {
        RetireOptConn(Replace(g.Mut(), none), io)
        sl.has_conn.Store(false)
    }
    g.Unlock()
    sl.claimed.Store(false)
    _ = pool.in_use.Add(-1)
    pool.sem.Release(1)
}

/// Immediately abandons the connection without returning it to the pool.
/// Requires no Io and releases the slot and semaphore permit immediately.
export PooledConn.Discard(self) {
    PooledConn(pool, slot, guard) := self
    var g := guard
    sl := &pool.slots.Items()[slot]
    ClearSlot(g.Mut())
    sl.has_conn.Store(false)
    g.Unlock()
    sl.claimed.Store(false)
    _ = pool.in_use.Add(-1)
    pool.sem.Release(1)
}
