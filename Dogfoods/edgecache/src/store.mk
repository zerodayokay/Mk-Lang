// Why: cached representations need a lifetime independent of their origin.
// What: a versioned origin catalog, a byte-limited LRU, and their counters.
// How: all keys and content are immutable views in the replay arena. The
// bounded arrays store those views, byte counts and a logical access order.
// A refresh can observe a new revision while a regular hit is still fresh.

const OriginSlots = 64
const CacheSlots = 16
const DefaultBytes = 8192

struct Asset {
    key: str
    body: str
    revision: int
    lifetime: int
    private: bool
}

const EmptyAsset = Asset(key: "", body: "", revision: 0, lifetime: 0, private: false)

struct Entry {
    asset: Asset
    expires: int
    touched: int
}

const EmptyEntry = Entry(asset: EmptyAsset, expires: 0, touched: 0)

struct Stats {
    requests: int
    hits: int
    misses: int
    validations: int
    bypasses: int
    evictions: int
    expired: int
    transfers: int
}

const ZeroStats = Stats(
    requests: 0,
    hits: 0,
    misses: 0,
    validations: 0,
    bypasses: 0,
    evictions: 0,
    expired: 0,
    transfers: 0,
)

struct Store {
    catalog: [64]Asset
    slots: [16]Entry
    now: int
    generation: int
    used: int
    limit: int
    stats: Stats
}

Store.New(): Store {
    return Store(
        catalog: [EmptyAsset; OriginSlots],
        slots: [EmptyEntry; CacheSlots],
        now: 0,
        generation: 0,
        used: 0,
        limit: DefaultBytes,
        stats: ZeroStats,
    )
}

Store.Source(&self, key: str): ?int {
    for i in 0..OriginSlots {
        if self.catalog[i].key == key {
            return some(i)
        }
    }
    return none
}

// Each publication gets a distinct validator, including a recreation after
// deletion. A transition to private or zero lifetime revokes old copies.
Store.Publish(mut self, asset: Asset into self): bool {
    i := self.Source(asset.key) else {
        self.Source("") else { return false }
    }
    self.generation += 1
    self.catalog[i] = asset
    self.catalog[i].revision = self.generation
    if asset.private || asset.lifetime == 0 {
        self.Purge(asset.key)
    }
    return true
}

Store.Revoke(mut self, key: str): bool {
    self.Purge(key)
    i := self.Source(key) else {
        return false
    }
    self.catalog[i] = EmptyAsset
    return true
}

Store.Lookup(&self, key: str): ?int {
    for i in 0..CacheSlots {
        if self.slots[i].asset.key == key {
            return some(i)
        }
    }
    return none
}

Store.Remove(mut self, i: int) {
    self.used -= self.slots[i].asset.body.Len()
    self.slots[i] = EmptyEntry
}

Store.Purge(mut self, key: str) {
    if i := self.Lookup(key) {
        self.Remove(i)
    }
}

Store.Flush(mut self) {
    for i in 0..CacheSlots {
        self.Remove(i)
    }
}

Store.Advance(mut self, seconds: int) {
    self.now += seconds
    for i in 0..CacheSlots {
        if self.slots[i].asset.key != "" && self.slots[i].expires <= self.now {
            self.stats.expired += 1
            self.Remove(i)
        }
    }
}

// Eviction uses the access counter as a tie breaker for requests in the
// same simulated second. It returns the slot for the incoming entry.
Store.Evict(mut self): int {
    var oldest := -1
    for i in 0..CacheSlots {
        if self.slots[i].asset.key == "" {
            continue
        }
        if oldest < 0 || self.slots[i].touched < self.slots[oldest].touched {
            oldest = i
        }
    }
    Assert(oldest >= 0)
    self.Remove(oldest)
    self.stats.evictions += 1
    return oldest
}

Store.Resize(mut self, bytes: int) {
    self.limit = bytes
    for self.used > bytes {
        _ = self.Evict()
    }
}

// Replace the old revision before checking space. An oversize update
// invalidates that revision without evicting unrelated entries.
Store.Insert(mut self, asset: Asset into self) {
    self.Purge(asset.key)
    cost := asset.body.Len()
    if asset.private || asset.lifetime == 0 || cost > self.limit {
        return
    }
    for self.used > self.limit - cost {
        _ = self.Evict()
    }
    i := self.Lookup("") else { self.Evict() }
    self.used += cost
    self.slots[i] = Entry(asset: asset, expires: self.now + asset.lifetime, touched: self.stats.requests)
}

struct Reply {
    status: int
    result: str
    asset: Asset
    remaining: int
}

Store.Request(mut self, key: str, refresh: bool, personalized: bool): Reply from self {
    self.stats.requests += 1
    source := self.Source(key) else {
        self.stats.misses += 1
        return Reply(status: 404, result: "missing", asset: EmptyAsset, remaining: 0)
    }
    current := self.catalog[source]
    if personalized || current.private || current.lifetime == 0 {
        self.stats.bypasses += 1
        return Reply(status: 200, result: "private", asset: current, remaining: 0)
    }
    if i := self.Lookup(key) {
        if !refresh {
            self.stats.hits += 1
            self.slots[i].touched = self.stats.requests
            left := self.slots[i].expires - self.now
            return Reply(status: 200, result: "hit", asset: self.slots[i].asset, remaining: left)
        }
        if self.slots[i].asset.revision == current.revision {
            self.stats.validations += 1
            self.slots[i].touched = self.stats.requests
            self.slots[i].expires = self.now + current.lifetime
            return Reply(status: 200, result: "validated", asset: current, remaining: current.lifetime)
        }
    }
    self.stats.misses += 1
    self.Insert(current)
    return Reply(status: 200, result: "miss", asset: current, remaining: current.lifetime)
}

// Check the complete store after a command. A replay failure should
// identify the first bad operation even if a later flush hides its effects.
Store.Audit(&self): int {
    var bytes := 0
    var count := 0
    for i in 0..CacheSlots {
        slot := self.slots[i]
        if slot.asset.key == "" {
            continue
        }
        Assert(slot.expires > self.now)
        Assert(slot.touched > 0 && slot.touched <= self.stats.requests)
        Assert(!slot.asset.private && slot.asset.lifetime > 0)
        Assert(self.Lookup(slot.asset.key).Must() == i)
        source := self.Source(slot.asset.key).Must()
        Assert(!self.catalog[source].private)
        Assert(self.catalog[source].revision >= slot.asset.revision)
        bytes += slot.asset.body.Len()
        count += 1
    }
    Assert(bytes == self.used && bytes <= self.limit)
    s := self.stats
    Assert(s.requests == s.hits + s.misses + s.validations + s.bypasses)
    return count
}
