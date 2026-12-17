// Why: lock-free code often needs two words changed as one: a pointer and
// the version count that defeats ABA, or the head and tail of a queue.
//
// What: Atomic128, a 16-byte word of two u64 halves, with New, Load, Store,
// Swap and CompareExchange, each taking the memory orders of Atomic[T]
// (atomic.Order) as const parameters and stating the same clauses.
//
// How: two raw.Atomic[u64] words in an align(16) struct, so the pair is
// one aligned 16-byte block; the instructions are std.core's
// (core.Atomic128Cas and its siblings), since std.atomic holds no unsafe
// code. Each operation is a compare-exchange of the whole block: lock
// cmpxchg16b on x86-64, which is SeqCst whatever the order, and an
// exclusive pair loop on aarch64 (ldxp and stxp for Relaxed, ldaxp and
// stlxp for any other order). So every operation is at least as strong as
// its order. A Load writes back the pair it read; every Atomic128 is in
// writable memory, a `var` global's static data included (a const cannot
// hold one, E1002). Each operation first checks that the word
// is one aligned 16-byte block (a packed struct can hold it below its
// alignment) and panics with code 1 otherwise. Unordered is lowered as
// Relaxed.
// The instructions are inline assembly, which cannot run at compile time:
// New can, the other operations are E0901 there.

import std.core
import std.raw

/// A 16-byte atomic word: two u64 halves, lo and hi, read and written
/// whole, with the memory order of each operation given at the call. A
/// task never sees lo from one write and hi from another. It is 16 bytes
/// aligned to 16, unique, Send and Share, and never Freeze; a `var` global
/// may hold one. No operation allocates or takes an Io. Only New runs at
/// compile time: the others are inline assembly (E0901 there). A packed
/// struct may hold one below its alignment: borrowing it there, a method
/// call included, is E1101 outside unsafe, and an operation on such a word
/// panics before it touches it.
export align(16) struct Atomic128 {
    lo: raw.Atomic[u64]
    hi: raw.Atomic[u64]
}

/// Returns an Atomic128 holding lo and hi. O(1); it allocates nothing, so
/// a `var` global may be initialized with it.
export Atomic128.New(lo: u64, hi: u64): Atomic128 {
    return Atomic128(lo: raw.Atomic[u64].New(lo), hi: raw.Atomic[u64].New(hi))
}

/// Returns the pair the word holds, read whole. o is Relaxed, Acquire,
/// SeqCst or Unordered (E0706 otherwise). The read writes the same pair
/// back, so the word's cache line is written as by a Store. O(1); it
/// allocates nothing.
export Atomic128.Load(&self, const o: Order): (lo: u64, hi: u64)
    requires o.CanLoad() {
    // Edge: the caller's order o or stronger (an Acquire or SeqCst load
    // pairs with a Release or SeqCst write of the same word).
    return core.Atomic128Load(&self.lo, &self.hi, o.v)
}

/// Sets the word to (lo, hi), written whole. o is Relaxed, Release, SeqCst
/// or Unordered (E0706 otherwise). Lock-free: it retries only while other
/// tasks change the word. It allocates nothing.
export Atomic128.Store(&self, lo: u64, hi: u64, const o: Order)
    requires o.CanStore() {
    // Edge: the caller's order o or stronger (a Release or SeqCst store
    // pairs with an Acquire or SeqCst read of the same word).
    core.Atomic128Store(&self.lo, &self.hi, lo, hi, o.v)
}

/// Sets the word to (lo, hi) and returns the pair it held, in one
/// read-modify-write. Any order but Unordered. Lock-free, as Store. It
/// allocates nothing.
export Atomic128.Swap(&self, lo: u64, hi: u64, const o: Order): (lo: u64, hi: u64)
    requires o.CanModify() {
    // Edge: the caller's order o or stronger, on both the read and the
    // write.
    return core.Atomic128Swap(&self.lo, &self.hi, lo, hi, o.v)
}

/// Sets the word to (new_lo, new_hi) if it holds (old_lo, old_hi), comparing
/// both halves. lo and hi are what the word held either way, so a retry
/// loop needs no second load. ok is true when the word held the old pair:
/// then the read-modify-write has order success. Otherwise nothing is
/// written, and the read is a load of order failure, which may be stronger
/// than success but cannot release. Strong: ok is false only when (lo, hi)
/// differs from the old pair. O(1) on x86-64; it allocates nothing.
export Atomic128.CompareExchange(
    &self,
    old_lo: u64,
    old_hi: u64,
    new_lo: u64,
    new_hi: u64,
    const success: Order,
    const failure: Order,
): (ok: bool, lo: u64, hi: u64)
    requires success.CanModify()
    requires failure.CanLoad() && failure.CanModify() {
    // Edge: the caller's orders or stronger, success on the
    // read-modify-write and failure on the read alone.
    r := core.Atomic128Cas(&self.lo, &self.hi, old_lo, old_hi, new_lo, new_hi, success.v, failure.v)
    return (ok: r.lo == old_lo && r.hi == old_hi, lo: r.lo, hi: r.hi)
}
