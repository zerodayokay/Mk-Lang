// Why: sets of small integers (visited nodes, flags) need one bit per member
// and constant-time tests, without a heap allocation per set; dynamic tables
// also need a heap-backed bitset that grows on demand and iterates set bits.
//
// What: Bitset (fixed arena bits), HeapBitset (growing heap bits with
// Reserve, Resize and Free), BitsetIterOnes and NextSetBit on borrowed words.
//
// How: bit i lives in word i >> 6 at bit i & 63, and bits past Len() in the
// last live word always stay zero. Count, Difference, Union, Intersect and
// IterOnes operate a word at a time. Spare capacity holds no live words.
// All raw word access uses mem_slots.mk helpers.

import std.raw

/// A set of small integers: a fixed number of bits, numbered from 0 to
/// Len() - 1 and all clear at New, in 64-bit words in an arena. Set,
/// Remove and Has are O(1); Count is O(Len() / 64).
export view struct Bitset {
    ptr: *u64
    bits: int
    alloc: &Alloc
}

/// A dynamically growing set of small integers backed by an explicit heap
/// Alloc, in 64-bit words. Outgrown word buffers are freed immediately on
/// growth. Linear: end it with Free.
export linear view struct HeapBitset {
    ptr: *u64
    bits: int
    cap: int
    owner: *Alloc
}

unsafe impl Send for HeapBitset {}
unsafe impl Share for HeapBitset {}

/// An iterator over the indices of set bits in a Bitset or HeapBitset in
/// ascending order, stepping via Ctz64.
export view struct BitsetIterOnes {
    ptr: *u64
    words: int
    word_idx: int
    cur: u64
    marker: [0]&u64
}

/// The next set bit index in ascending order, or none after the last.
/// Steps one set bit per call via Ctz64; allocates nothing.
export BitsetIterOnes.Next(mut self): ?int {
    for self.cur == 0 {
        if self.word_idx >= self.words {
            return none
        }
        self.cur = *SlotRef(self.ptr, self.word_idx)
        self.word_idx += 1
    }
    tz := raw.Ctz64(self.cur)
    self.cur = self.cur & (self.cur - 1)
    return some(((self.word_idx - 1) << 6) + tz)
}

// BitWords is the number of words that hold bits bits: ceil(bits / 64).
BitWords(bits: int): int {
    if bits & 63 != 0 {
        return (bits >> 6) + 1
    }
    return bits >> 6
}

BitCountWords(ptr: *u64, words: int): int {
    var c := 0
    for k in 0..words {
        c += raw.Popcount64(*SlotRef(ptr, k))
    }
    return c
}

BitClearWords(ptr: *u64, words: int) {
    for k in 0..words {
        SlotWrite(ptr, k, 0)
    }
}

// Both sets have zero padding, so a shorter right operand leaves the
// remaining bits of the last shared word alone.
BitDifference(ptr: *u64, bits: int, other: *u64, other_bits: int) {
    shared := if bits < other_bits { bits } else { other_bits }
    for k in 0..BitWords(shared) {
        w := SlotMut(ptr, k)
        *w = *w & ~*SlotRef(other, k)
    }
}

// The caller has BitWords(bits) readable words. Borrowed words may have
// dirty padding. If even the first match is in it, there is no result.
BitNext(ptr: *u64, bits: int, start: int): ?int {
    if start < 0 {
        raw.Fail(2, "NextSetBit: negative start")
    }
    if start >= bits {
        return none
    }
    words := BitWords(bits)
    var k := start >> 6
    var w := *SlotRef(ptr, k) & (~u64(0) << (start & 63))
    for w == 0 {
        k += 1
        if k == words {
            return none
        }
        w = *SlotRef(ptr, k)
    }
    i := (k << 6) + raw.Ctz64(w)
    if i >= bits {
        return none
    }
    return some(i)
}

/// The first set bit in start..bits, or none if the range is empty or
/// all clear. Bit 0 is the low bit of words[0]. Ignores padding and spare
/// words. Panics (code 2) if start or bits is negative or words is too
/// short for bits. O(words scanned). Allocates nothing.
export NextSetBit(words: []u64, bits: int, start: int): ?int {
    if bits < 0 || BitWords(bits) > words.Len() {
        raw.Fail(2, "NextSetBit: invalid bit length")
    }
    return BitNext(raw.Data(words), bits, start)
}

/// A Bitset of bits bits, all clear. Fails with OutOfMemory when a cannot
/// give the ceil(bits / 64) words; panics (code 2) when bits < 0.
/// O(bits / 64); allocates the words, zero-filled, from a.
export Bitset.New(a: &Arena, bits: int): OutOfMemory!Bitset {
    if bits < 0 {
        raw.Fail(2, "Bitset.New: negative length")
    }
    s := try a.Slice[u64](BitWords(bits))
    return Bitset(ptr: raw.DataMut(s), bits, alloc: a.Alloc())
}

// BitWord is the index of the word holding bit i, after the bounds check
// (code 2); op names the caller in the panic. The index is below
// BitWords(b.bits), so it is a word New allocated.
BitWord(b: &Bitset, i: int, op: str): int {
    if i < 0 || i >= b.bits {
        raw.Fail(2, op)
    }
    return i >> 6
}

/// Sets bit i; panics (code 2) unless 0 <= i < Len(). O(1).
export Bitset.Set(mut self, i: int) {
    w := SlotMut(self.ptr, BitWord(&self, i, "Bitset.Set: index out of range"))
    *w = *w | (u64(1) << (i & 63))
}

/// Clears bit i; panics (code 2) unless 0 <= i < Len(). O(1).
export Bitset.Remove(mut self, i: int) {
    w := SlotMut(self.ptr, BitWord(&self, i, "Bitset.Remove: index out of range"))
    *w = *w & ~(u64(1) << (i & 63))
}

/// Whether bit i is set; panics (code 2) unless 0 <= i < Len(). O(1).
export Bitset.Has(&self, i: int): bool {
    w := SlotRef(self.ptr, BitWord(self, i, "Bitset.Has: index out of range"))
    return (*w >> (i & 63)) & 1 != 0
}

/// The number of set bits, counted a word at a time. O(Len() / 64);
/// allocates nothing.
export Bitset.Count(&self): int {
    return BitCountWords(self.ptr, BitWords(self.bits))
}

/// The number of bits, set or not, fixed at New. O(1).
export Bitset.Len(&self): int {
    return self.bits
}

/// Clears every bit in place a word at a time. O(Len() / 64).
export Bitset.ClearAll(mut self) {
    BitClearWords(self.ptr, BitWords(self.bits))
}

/// Clears the bits also set in other. Preserves Len() even when the two
/// lengths differ. O(words in the shorter set). Allocates nothing.
export Bitset.Difference(mut self, other: &Bitset) {
    BitDifference(self.ptr, self.bits, other.ptr, other.bits)
}

/// The first set bit at or after start, or none if there is no such bit.
/// Panics (code 2) for negative start. O(words scanned). Allocates nothing.
export Bitset.NextSetBit(&self, start: int): ?int {
    return BitNext(self.ptr, self.bits, start)
}

/// An iterator over all set bit indices in ascending order. O(1); allocates
/// nothing.
export Bitset.IterOnes(&self): BitsetIterOnes from self {
    return BitsetIterOnes(
        ptr: self.ptr,
        words: BitWords(self.bits),
        word_idx: 0,
        cur: 0,
        marker: [],
    )
}

// Only live words move. Reserving room leaves the logical length alone.
HeapBitGrow(b: mut HeapBitset, a: &Alloc, words: int, op: str): OutOfMemory!void {
    if words <= b.cap {
        return
    }
    OwnerCheck(a, b.owner, op)
    c := NextCap(b.cap, words)
    q := GrowSlots[u64](a, b.ptr, BitWords(b.bits), b.cap, c, true)
    if raw.IsNull(q) {
        fail OutOfMemory
    }
    b.ptr = q
    b.cap = c
}

HeapBitEnsure(b: mut HeapBitset, a: &Alloc, need_bits: int): OutOfMemory!void {
    old_words := BitWords(b.bits)
    need_words := BitWords(need_bits)
    try HeapBitGrow(b, a, need_words, "HeapBitset")
    for k in old_words..need_words {
        SlotWrite(b.ptr, k, 0)
    }
    b.bits = need_bits
}

/// An empty dynamically growing bitset backed by a. Panics (code 12) on
/// growth or Free with another allocator. O(1); allocates nothing until
/// growth.
export HeapBitset.New(a: &Alloc): HeapBitset {
    return HeapBitset(ptr: Dangling[u64](), bits: 0, cap: 0, owner: raw.Of(a))
}

/// The largest bit length that fits without growth, rounded to whole
/// words and capped at the largest int. O(1). Allocates nothing.
export HeapBitset.Cap(&self): int {
    if self.cap > MaxBytes >> 6 {
        return MaxBytes
    }
    return self.cap << 6
}

/// Makes room for n more bits without changing Len() or the bits. On
/// success Cap() >= Len() + n. Panics for negative n (code 2) or growth
/// with another allocator (code 12). OutOfMemory if the sum overflows
/// or growth fails, leaving self unchanged. O(1) when the room is there.
/// Otherwise grows in place or copies the live words and frees the old buffer.
export HeapBitset.Reserve(mut self, a: &Alloc, n: int): OutOfMemory!void {
    if n < 0 {
        raw.Fail(2, "HeapBitset.Reserve: negative count")
    }
    if n > MaxBytes - self.bits {
        fail OutOfMemory
    }
    try HeapBitGrow(mut self, a, BitWords(self.bits + n), "HeapBitset.Reserve")
}

/// Resizes the bitset to bits bits, zero-initializing new bits or clearing
/// truncated bits. Panics (code 2) when bits < 0, or (code 12) on wrong
/// allocator when growing. O(max(Len(), bits) / 64).
export HeapBitset.Resize(mut self, a: &Alloc, bits: int): OutOfMemory!void {
    if bits < 0 {
        raw.Fail(2, "HeapBitset.Resize: negative length")
    }
    if bits > self.bits {
        try HeapBitEnsure(mut self, a, bits)
        return
    }
    if bits == self.bits {
        return
    }
    old_words := BitWords(self.bits)
    new_words := BitWords(bits)
    rem := bits & 63
    if rem != 0 {
        w := SlotMut(self.ptr, new_words - 1)
        *w = *w & ((u64(1) << rem) - 1)
    }
    for k in new_words..old_words {
        SlotWrite(self.ptr, k, 0)
    }
    self.bits = bits
}

/// Sets bit i, dynamically growing the bitset with a if i >= Len(). Panics
/// (code 2) when i < 0, or (code 12) on wrong allocator when growing.
/// OutOfMemory if i + 1 overflows or growth fails, leaving self unchanged.
/// O(1) within Len(), amortized O(1) for successive indices. A jump past
/// Len() zeroes new words and a relocation copies the live words.
export HeapBitset.Set(mut self, a: &Alloc, i: int): OutOfMemory!void {
    if i < 0 {
        raw.Fail(2, "HeapBitset.Set: negative index")
    }
    if i == MaxBytes {
        fail OutOfMemory
    }
    if i >= self.bits {
        try HeapBitEnsure(mut self, a, i + 1)
    }
    w := SlotMut(self.ptr, i >> 6)
    *w = *w | (u64(1) << (i & 63))
}

/// Clears bit i; no-op when i >= Len(). Panics (code 2) when i < 0. O(1).
export HeapBitset.Remove(mut self, i: int) {
    if i < 0 {
        raw.Fail(2, "HeapBitset.Remove: negative index")
    }
    if i >= self.bits {
        return
    }
    w := SlotMut(self.ptr, i >> 6)
    *w = *w & ~(u64(1) << (i & 63))
}

/// Whether bit i is set; false when i >= Len(). Panics (code 2) when i < 0.
/// O(1).
export HeapBitset.Has(&self, i: int): bool {
    if i < 0 {
        raw.Fail(2, "HeapBitset.Has: negative index")
    }
    if i >= self.bits {
        return false
    }
    w := SlotRef(self.ptr, i >> 6)
    return (*w >> (i & 63)) & 1 != 0
}

/// The number of set bits, counted a word at a time. O(Len() / 64).
export HeapBitset.Count(&self): int {
    return BitCountWords(self.ptr, BitWords(self.bits))
}

/// The current logical bit length (highest reachable index + 1, or set via
/// Resize). O(1).
export HeapBitset.Len(&self): int {
    return self.bits
}

/// Clears every bit in place a word at a time, preserving Len() and
/// capacity. O(Len() / 64).
export HeapBitset.ClearAll(mut self) {
    BitClearWords(self.ptr, BitWords(self.bits))
}

/// Clears the bits also set in other. Preserves Len() and Cap() even when
/// the lengths differ. O(words in the shorter set). Allocates nothing.
export HeapBitset.Difference(mut self, other: &HeapBitset) {
    BitDifference(self.ptr, self.bits, other.ptr, other.bits)
}

/// The first set bit at or after start, or none if there is no such bit.
/// Panics (code 2) for negative start. O(words scanned). Allocates nothing.
export HeapBitset.NextSetBit(&self, start: int): ?int {
    return BitNext(self.ptr, self.bits, start)
}

/// Unions other into self at word granularity, growing self with a if
/// other.Len() > self.Len(). Panics (code 12) when a is not the owner on
/// growth. O(max(Len(), other.Len()) / 64).
export HeapBitset.Union(mut self, a: &Alloc, other: &HeapBitset): OutOfMemory!void {
    if other.bits > self.bits {
        try HeapBitEnsure(mut self, a, other.bits)
    }
    m := BitWords(other.bits)
    for k in 0..m {
        w := SlotMut(self.ptr, k)
        *w = *w | *SlotRef(other.ptr, k)
    }
}

/// Intersects other into self at word granularity, clearing bits absent in
/// other. O(Len() / 64).
export HeapBitset.Intersect(mut self, other: &HeapBitset) {
    sw := BitWords(self.bits)
    ow := BitWords(other.bits)
    m := if sw < ow { sw } else { ow }
    for k in 0..m {
        w := SlotMut(self.ptr, k)
        *w = *w & *SlotRef(other.ptr, k)
    }
    for k in m..sw {
        SlotWrite(self.ptr, k, 0)
    }
}

/// An iterator over all set bit indices in ascending order, using Ctz64.
/// O(1); allocates nothing.
export HeapBitset.IterOnes(&self): BitsetIterOnes from self {
    return BitsetIterOnes(
        ptr: self.ptr,
        words: BitWords(self.bits),
        word_idx: 0,
        cur: 0,
        marker: [],
    )
}

/// Frees the backing word buffer with a. Panics (code 12) when a is not the
/// owner allocator. O(1).
impl Free for HeapBitset {
    Free(self, a: &Alloc) {
        HeapBitset(ptr, cap, owner, ..) := self
        OwnerCheck(a, owner, "HeapBitset.Free")
        FreeSlots(a, ptr, cap)
    }
}
