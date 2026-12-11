// Why: equal payload types can have distinct identities and independent owners.
// What: tagged arena pools, and a delayed success, failure or cancellation.
// How: a phantom domain separates handles and one linear wrapper owns a result.

/// A slot and generation in domain D. D consumes no space.
export struct DomainHandle[D, T] {
    handle: Handle[T]
}

impl[D, T] Eq for DomainHandle[D, T] {
    Eq(&self, other: &Self): bool {
        return self.handle.idx == other.handle.idx && self.handle.ver == other.handle.ver
    }
}

impl[D, T] Hash for DomainHandle[D, T] {
    Hash(&self, h: mut Hasher) {
        h.U64(u64(self.handle.idx))
    }
}

/// A Pool whose handles also name a domain. Use distinct empty structs for
/// D to keep two tables of the same element type apart at compile time.
/// Pools sharing D have Pool's usual runtime generation checks.
export view struct DomainPool[D, T: Plain] {
    pool: Pool[T]
}

/// Creates an empty pool. O(1), no allocation.
export DomainPool[D, T].New(a: &Arena): DomainPool[D, T] {
    return DomainPool[D, T](pool: Pool[T].New(a))
}

/// Inserts a value. Amortized O(1), allocating when the slots grow.
export DomainPool[D, T].Add(mut self, value: T into self): OutOfMemory!DomainHandle[D, T] {
    return DomainHandle[D, T](handle: try self.pool.Add(value))
}

/// Borrows a live value, or none for a stale handle. O(1).
export DomainPool[D, T].Get(&self, h: DomainHandle[D, T]): ?&T {
    return self.pool.Get(h.handle)
}

/// Mutably borrows a live value, or none for a stale handle. O(1).
export DomainPool[D, T].GetMut(mut self, h: DomainHandle[D, T]): ?mut T {
    return self.pool.GetMut(h.handle)
}

/// Releases a live slot. Amortized O(1), allocating when the free list grows.
export DomainPool[D, T].Free(mut self, h: DomainHandle[D, T]): bool {
    return self.pool.Free(h.handle)
}

/// Number of live slots. O(1).
export nosuspend noalloc DomainPool[D, T].Len(&self): int {
    return self.pool.Len()
}

/// The three mutually exclusive ways a delayed operation can finish.
/// Each payload has its own type and can itself be linear.
export enum Completion[T, E] {
    Success(value: T)
    Failure(reason: E)
    Canceled
}

/// A completion that must be collected once, even if its payload is plain.
export linear struct Outcome[T, E] {
    result: Completion[T, E]
}

/// Transfers the completion into an owner. O(1), no allocation.
export nosuspend noalloc Outcome[T, E].New(result: Completion[T, E]): Outcome[T, E] from result {
    return Outcome[T, E](result: result)
}

/// Consumes the owner and transfers its payload to the caller. O(1).
export nosuspend noalloc Outcome[T, E].Take(self): Completion[T, E] from self {
    Outcome(result) := self
    return result
}
