// Why: Linux has no per-thread word Mk can read without a system call (bare-mode threads are cloned without a
// thread pointer, and the compiler has no %fs read), so every ThreadId was a gettid. Hot callers ask for the id
// many times per operation (the runtime's carrier lookups off a task stack, owner keys of C callbacks), which
// put thousands of system calls a second on every blocking-pool thread.
//
// What: ThreadId, answered from a cache keyed by stack address (CachedThreadId) for every thread ThreadStart
// made, by gettid otherwise (SlowThreadId), and the stack table protocol it reads (StackPublish, StackClear).
//
// How: a thread's stack is its own for its whole life, so the 64 KiB chunk of an address on it names the
// thread. TidCache maps a chunk (Fibonacci-hashed) to the stack table entry whose [lo, hi) holds it. A hit is
// checked against the entry under its sequence word: StackClaim and StackFree make it odd while they change
// lo and hi (and a freed entry keeps lo = hi = 0 until a claimant has published its own), so a reader that sees
// the same even sequence before and after reading the owner, lo and hi saw one thread's record, and the
// address it asked about lies on that thread's stack only if it is that thread. A miss (another chunk in the
// bucket, a stack the table does not hold, an address off the thread's own stack such as a task stack or the
// alternate signal stack) costs the gettid it always did, plus a scan of the claimed entries; only a miss on
// the thread's own stack refills the bucket. Async-signal-safe: atomic loads and stores and one system call.

import std.raw

/// Address bits below a stack chunk: one cache word stands for 64 KiB of one stack.
const TidChunkShift: u64 = 16
/// log2 of the cache words.
const TidCacheBits: u64 = 10
/// Cache words, 1024: far more than the hot stack chunks of a process's threads.
const TidCacheSlots: int = 1 << TidCacheBits
const TidCacheHashMult: u64 = 0x9E37_79B9_7F4A_7C15
/// Bits of the product the Fibonacci hash takes its bucket from (the top TidCacheBits of them).
const TidHashWordBits: u64 = 64
const TidCacheHashShift: u64 = TidHashWordBits - TidCacheBits
/// A cache word is chunk << TidIdxBits | (entry + 1): StackSlots + 1 fits in TidIdxBits bits.
const TidIdxBits: u64 = 10
const TidIdxMask: u64 = (1 << TidIdxBits) - 1
/// Byte offsets of an entry's words in the stack table (32-byte entries).
const StackEntryBytes: int = 32
const StackLoOff: int = 8
const StackHiOff: int = 16
const StackSeqOff: int = 24
const SeqOddBit: u64 = 1

/// TidCache: each word 0 (empty) or a chunk and the stack table entry holding it; only reached atomically.
var TidCache: [TidCacheSlots]u64 = [0; TidCacheSlots]

// TidCacheWord is cache word i as an atomic.
TidCacheWord(i: int): *raw.Atomic[u64] {
    unsafe "word i of the cache, an aligned u64 only reached atomically" {
        return raw.PtrCast[u64, raw.Atomic[u64]](raw.Offset(raw.Of(&TidCache[0]), i))
    }
}

// StackWord is the 8-byte word at off in entry i of table t, as an atomic.
StackWord(t: *u8, i: int, off: int): *raw.Atomic[u64] {
    unsafe "entry i of the table, 32-byte aligned, holds off + 8 bytes" {
        return raw.PtrCast[u8, raw.Atomic[u64]](raw.Offset(t, i * StackEntryBytes + off))
    }
}

// TidBucket is chunk's cache word.
TidBucket(chunk: u64): int {
    return Trunc[int]((chunk *% TidCacheHashMult) >> TidCacheHashShift)
}

// StackPublish writes [lo, hi) into entry i of t, which the calling thread has just claimed (its owner word
// holds its tid), under the entry's sequence word.
StackPublish(t: *u8, i: int, lo: uint, hi: uint) {
    unsafe "entry i is the caller's" {
        // Edge: seq_cst; odd before lo and hi change, even after, as CachedThreadId reads them.
        _ = (*StackWord(t, i, StackSeqOff)).Add(SeqOddBit)
        (*StackWord(t, i, StackLoOff)).Store(u64(lo))
        (*StackWord(t, i, StackHiOff)).Store(u64(hi))
        _ = (*StackWord(t, i, StackSeqOff)).Add(SeqOddBit)
    }
}

// StackClear zeroes lo and hi of entry i of t, the calling thread's, under its sequence word, before the
// owner word is given back.
StackClear(t: *u8, i: int) {
    unsafe "entry i is the caller's" {
        _ = (*StackWord(t, i, StackSeqOff)).Add(SeqOddBit)
        (*StackWord(t, i, StackLoOff)).Store(0)
        (*StackWord(t, i, StackHiOff)).Store(0)
        _ = (*StackWord(t, i, StackSeqOff)).Add(SeqOddBit)
    }
}

/// ThreadId is the calling thread's OS id.
/// O(1) without a system call on a thread ThreadStart made, from its own stack, once its stack chunk is
/// cached; otherwise one gettid and a scan of the claimed stack table entries. Allocates nothing.
export ThreadId(): u64 {
    var marker: u8 = 0
    var addr: uint = 0
    unsafe "the address of a local of this frame, on the calling thread's current stack" {
        addr = raw.Addr(raw.OfMut(mut marker))
    }
    tid := CachedThreadId(addr)
    if tid != 0 {
        return tid
    }
    return SlowThreadId(addr)
}

// CachedThreadId is the id of the thread whose stack holds addr, when the cache names a table entry whose
// stable record holds addr; 0 otherwise.
CachedThreadId(addr: uint): u64 {
    // Edge: as ThreadStackBounds' Load.
    pg := Stacks.page.Load()
    if pg == 0 {
        return 0
    }
    chunk := u64(addr) >> TidChunkShift
    var w: u64 = 0
    unsafe "a word of the static cache, only reached atomically" {
        w = (*TidCacheWord(TidBucket(chunk))).Load()
    }
    if w == 0 || (w >> TidIdxBits) != chunk {
        return 0
    }
    i := Trunc[int](w & TidIdxMask) - 1
    if i < 0 || i >= StackSlots {
        return 0
    }
    unsafe "the published table, never unmapped; every word read is atomic" {
        t := raw.FromAddr[u8](Trunc[uint](pg))
        // Edge: seq_cst loads; an unchanged even sequence around them means no StackPublish or StackClear
        // overlapped the reads of the owner, lo and hi.
        seq := (*StackWord(t, i, StackSeqOff)).Load()
        if seq & SeqOddBit != 0 {
            return 0
        }
        tid := (*StackTid(t, i)).Load()
        lo := (*StackWord(t, i, StackLoOff)).Load()
        hi := (*StackWord(t, i, StackHiOff)).Load()
        if (*StackWord(
            t,
            i,
            StackSeqOff,
        )).Load() != seq || tid == 0 || u64(addr) < lo || u64(addr) >= hi {
            return 0
        }
        return u64(tid)
    }
}

// SlowThreadId asks the kernel, then caches addr's chunk when it lies on the calling thread's own stack as
// its stack table entry records it.
SlowThreadId(addr: uint): u64 {
    var tid: u64 = 0
    unsafe "a system call that passes no memory, only values and handles" {
        tid = Trunc[u64](Syscall(Nrs().gettid, 0, 0, 0, 0, 0, 0))
    }
    // Edge: acquires Stacks.page publication and RaiseStackHigh's monotonic bound.
    pg := Stacks.page.Load()
    if pg == 0 {
        return tid
    }
    unsafe "the published table; a matching owner word is this thread's own entry, whose lo and hi it wrote" {
        t := raw.FromAddr[u8](Trunc[uint](pg))
        n := Trunc[int](Stacks.high.Load())
        me := Trunc[u32](tid)
        for i in 0..n {
            if (*StackTid(t, i)).Load() != me {
                continue
            }
            lo := (*StackWord(t, i, StackLoOff)).Load()
            hi := (*StackWord(t, i, StackHiOff)).Load()
            if u64(addr) >= lo && u64(addr) < hi {
                chunk := u64(addr) >> TidChunkShift
                // Edge: relaxed would do (every hit is checked against the entry); seq_cst for simplicity.
                (*TidCacheWord(TidBucket(chunk))).Store((chunk << TidIdxBits) | Trunc[u64](i + 1))
            }
            break
        }
    }
    return tid
}
