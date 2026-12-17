// Why: VMs, JavaScript SharedArrayBuffer, Wasm linear memory, and IPC ring
// buffers need safe concurrent mixed-width tear-free loads, stores, seq-cst
// read-modify-writes, and element-wise bulk copies over one shared byte range,
// which typed Atomic[T] forbids when accesses of different widths overlap.
//
// What: SharedBytes with FromMut, FromAtomic, Len, Sub, and 8/16/32/64-bit
// Load, Store, Swap, FetchAdd, FetchSub, FetchAnd, FetchOr, FetchXor,
// CompareExchange, Copy, and Fill.
//
// How: wraps core.SharedBytesCore (zero unsafe in std.atomic). Every access
// checks byte bounds (panics with code 2) and natural alignment of the target
// address (panics with code 1) before running a single hardware-width inline
// assembly operation in std.core. Load and Store take a compile-time Order
// (Unordered, Relaxed, Acquire/Release, SeqCst); RMW and CompareExchange are
// sequentially consistent. Because the operations use inline assembly, they
// cannot run at compile time (E0901).

import std.core

/// A shared, bounds- and alignment-checked view over a contiguous byte range
/// supporting concurrent mixed-width tear-free operations at 1, 2, 4, and 8
/// byte widths. Send and Share: share &SharedBytes across tasks and threads
/// while its loan keeps the backing slice exclusively owned (FromMut) or
/// atomically shared (FromAtomic).
export view struct SharedBytes {
    c: core.SharedBytesCore
}

/// Creates a SharedBytes view borrowing a mutable byte slice exclusively for
/// the view's lifetime, preventing non-atomic data races against `buf`. O(1).
export SharedBytes.FromMut(buf: mut []u8): SharedBytes from buf {
    return SharedBytes(c: core.SharedBytesFromMut(buf))
}

/// Creates a SharedBytes view borrowing a shared slice of 1-byte atomics. O(1).
export SharedBytes.FromAtomic(buf: []Atomic[u8]): SharedBytes from buf {
    return SharedBytes(c: core.SharedBytesFromSlice(buf))
}

/// Returns the byte length of this view. O(1).
export SharedBytes.Len(&self): int {
    return core.SharedBytesLen(&self.c)
}

/// Returns a sub-view covering bytes [start, end). Panics (code 2) if out of
/// range. O(1).
export SharedBytes.Sub(&self, start: int, end: int): SharedBytes from self {
    return SharedBytes(c: core.SharedBytesSub(&self.c, start, end))
}

// ---- 1-byte elements ----

/// Loads the u8 at byte offset `off` with order `o`. Panics (code 2) if out of range.
export SharedBytes.Load8(&self, off: int, const o: Order): u8
    requires o.CanLoad() {
    return core.SharedBytesLoad8(&self.c, off, o.v)
}

/// Stores `v` at byte offset `off` with order `o`. Panics (code 2) if out of range.
export SharedBytes.Store8(&self, off: int, v: u8, const o: Order)
    requires o.CanStore() {
    core.SharedBytesStore8(&self.c, off, v, o.v)
}

/// Sequentially consistent exchange of the u8 at `off`; returns the old value.
export SharedBytes.Swap8(&self, off: int, v: u8): u8 {
    return core.SharedBytesSwap8(&self.c, off, v)
}

/// Sequentially consistent wrapping add on the u8 at `off`; returns the old value.
export SharedBytes.FetchAdd8(&self, off: int, v: u8): u8 {
    return core.SharedBytesAdd8(&self.c, off, v)
}

/// Sequentially consistent wrapping sub on the u8 at `off`; returns the old value.
export SharedBytes.FetchSub8(&self, off: int, v: u8): u8 {
    return core.SharedBytesSub8(&self.c, off, v)
}

/// Sequentially consistent bitwise and on the u8 at `off`; returns the old value.
export SharedBytes.FetchAnd8(&self, off: int, v: u8): u8 {
    return core.SharedBytesAnd8(&self.c, off, v)
}

/// Sequentially consistent bitwise or on the u8 at `off`; returns the old value.
export SharedBytes.FetchOr8(&self, off: int, v: u8): u8 {
    return core.SharedBytesOr8(&self.c, off, v)
}

/// Sequentially consistent bitwise xor on the u8 at `off`; returns the old value.
export SharedBytes.FetchXor8(&self, off: int, v: u8): u8 {
    return core.SharedBytesXor8(&self.c, off, v)
}

/// Sequentially consistent compare-exchange on the u8 at `off`.
export SharedBytes.CompareExchange8(
    &self,
    off: int,
    expected: u8,
    replacement: u8,
): (ok: bool, value: u8) {
    old := core.SharedBytesCas8(&self.c, off, expected, replacement)
    return (ok: old == expected, value: old)
}

/// Copies `count` 1-byte elements from `src` at `src_off` into `self` at `dst_off`,
/// handling overlapping ranges like memmove.
export SharedBytes.Copy8(&self, dst_off: int, src: &SharedBytes, src_off: int, count: int) {
    core.SharedBytesCopy8(&self.c, dst_off, &src.c, src_off, count)
}

/// Fills `count` 1-byte elements at `dst_off` with `v`.
export SharedBytes.Fill8(&self, dst_off: int, v: u8, count: int) {
    core.SharedBytesFill8(&self.c, dst_off, v, count)
}

// ---- 2-byte elements ----

/// Loads the 2-byte aligned u16 at `off` with order `o`. Panics on OOB (2) or misalignment (1).
export SharedBytes.Load16(&self, off: int, const o: Order): u16
    requires o.CanLoad() {
    return core.SharedBytesLoad16(&self.c, off, o.v)
}

/// Stores `v` into the 2-byte aligned u16 at `off` with order `o`.
export SharedBytes.Store16(&self, off: int, v: u16, const o: Order)
    requires o.CanStore() {
    core.SharedBytesStore16(&self.c, off, v, o.v)
}

/// Sequentially consistent exchange of the 2-byte aligned u16 at `off`; returns the old value.
export SharedBytes.Swap16(&self, off: int, v: u16): u16 {
    return core.SharedBytesSwap16(&self.c, off, v)
}

/// Sequentially consistent wrapping add on the 2-byte aligned u16 at `off`; returns the old value.
export SharedBytes.FetchAdd16(&self, off: int, v: u16): u16 {
    return core.SharedBytesAdd16(&self.c, off, v)
}

/// Sequentially consistent wrapping sub on the 2-byte aligned u16 at `off`; returns the old value.
export SharedBytes.FetchSub16(&self, off: int, v: u16): u16 {
    return core.SharedBytesSub16(&self.c, off, v)
}

/// Sequentially consistent bitwise and on the 2-byte aligned u16 at `off`; returns the old value.
export SharedBytes.FetchAnd16(&self, off: int, v: u16): u16 {
    return core.SharedBytesAnd16(&self.c, off, v)
}

/// Sequentially consistent bitwise or on the 2-byte aligned u16 at `off`; returns the old value.
export SharedBytes.FetchOr16(&self, off: int, v: u16): u16 {
    return core.SharedBytesOr16(&self.c, off, v)
}

/// Sequentially consistent bitwise xor on the 2-byte aligned u16 at `off`; returns the old value.
export SharedBytes.FetchXor16(&self, off: int, v: u16): u16 {
    return core.SharedBytesXor16(&self.c, off, v)
}

/// Sequentially consistent compare-exchange on the 2-byte aligned u16 at `off`.
export SharedBytes.CompareExchange16(
    &self,
    off: int,
    expected: u16,
    replacement: u16,
): (ok: bool, value: u16) {
    old := core.SharedBytesCas16(&self.c, off, expected, replacement)
    return (ok: old == expected, value: old)
}

/// Copies `count` 2-byte aligned elements from `src` at `src_off` into `self` at `dst_off`,
/// handling overlapping ranges like memmove.
export SharedBytes.Copy16(&self, dst_off: int, src: &SharedBytes, src_off: int, count: int) {
    core.SharedBytesCopy16(&self.c, dst_off, &src.c, src_off, count)
}

/// Fills `count` 2-byte aligned elements at `dst_off` with `v`.
export SharedBytes.Fill16(&self, dst_off: int, v: u16, count: int) {
    core.SharedBytesFill16(&self.c, dst_off, v, count)
}

// ---- 4-byte elements ----

/// Loads the 4-byte aligned u32 at `off` with order `o`. Panics on OOB (2) or misalignment (1).
export SharedBytes.Load32(&self, off: int, const o: Order): u32
    requires o.CanLoad() {
    return core.SharedBytesLoad32(&self.c, off, o.v)
}

/// Stores `v` into the 4-byte aligned u32 at `off` with order `o`.
export SharedBytes.Store32(&self, off: int, v: u32, const o: Order)
    requires o.CanStore() {
    core.SharedBytesStore32(&self.c, off, v, o.v)
}

/// Sequentially consistent exchange of the 4-byte aligned u32 at `off`; returns the old value.
export SharedBytes.Swap32(&self, off: int, v: u32): u32 {
    return core.SharedBytesSwap32(&self.c, off, v)
}

/// Sequentially consistent wrapping add on the 4-byte aligned u32 at `off`; returns the old value.
export SharedBytes.FetchAdd32(&self, off: int, v: u32): u32 {
    return core.SharedBytesAdd32(&self.c, off, v)
}

/// Sequentially consistent wrapping sub on the 4-byte aligned u32 at `off`; returns the old value.
export SharedBytes.FetchSub32(&self, off: int, v: u32): u32 {
    return core.SharedBytesSub32(&self.c, off, v)
}

/// Sequentially consistent bitwise and on the 4-byte aligned u32 at `off`; returns the old value.
export SharedBytes.FetchAnd32(&self, off: int, v: u32): u32 {
    return core.SharedBytesAnd32(&self.c, off, v)
}

/// Sequentially consistent bitwise or on the 4-byte aligned u32 at `off`; returns the old value.
export SharedBytes.FetchOr32(&self, off: int, v: u32): u32 {
    return core.SharedBytesOr32(&self.c, off, v)
}

/// Sequentially consistent bitwise xor on the 4-byte aligned u32 at `off`; returns the old value.
export SharedBytes.FetchXor32(&self, off: int, v: u32): u32 {
    return core.SharedBytesXor32(&self.c, off, v)
}

/// Sequentially consistent compare-exchange on the 4-byte aligned u32 at `off`.
export SharedBytes.CompareExchange32(
    &self,
    off: int,
    expected: u32,
    replacement: u32,
): (ok: bool, value: u32) {
    old := core.SharedBytesCas32(&self.c, off, expected, replacement)
    return (ok: old == expected, value: old)
}

/// Copies `count` 4-byte aligned elements from `src` at `src_off` into `self` at `dst_off`,
/// handling overlapping ranges like memmove.
export SharedBytes.Copy32(&self, dst_off: int, src: &SharedBytes, src_off: int, count: int) {
    core.SharedBytesCopy32(&self.c, dst_off, &src.c, src_off, count)
}

/// Fills `count` 4-byte aligned elements at `dst_off` with `v`.
export SharedBytes.Fill32(&self, dst_off: int, v: u32, count: int) {
    core.SharedBytesFill32(&self.c, dst_off, v, count)
}

// ---- 8-byte elements ----

/// Loads the 8-byte aligned u64 at `off` with order `o`. Panics on OOB (2) or misalignment (1).
export SharedBytes.Load64(&self, off: int, const o: Order): u64
    requires o.CanLoad() {
    return core.SharedBytesLoad64(&self.c, off, o.v)
}

/// Stores `v` into the 8-byte aligned u64 at `off` with order `o`.
export SharedBytes.Store64(&self, off: int, v: u64, const o: Order)
    requires o.CanStore() {
    core.SharedBytesStore64(&self.c, off, v, o.v)
}

/// Sequentially consistent exchange of the 8-byte aligned u64 at `off`; returns the old value.
export SharedBytes.Swap64(&self, off: int, v: u64): u64 {
    return core.SharedBytesSwap64(&self.c, off, v)
}

/// Sequentially consistent wrapping add on the 8-byte aligned u64 at `off`; returns the old value.
export SharedBytes.FetchAdd64(&self, off: int, v: u64): u64 {
    return core.SharedBytesAdd64(&self.c, off, v)
}

/// Sequentially consistent wrapping sub on the 8-byte aligned u64 at `off`; returns the old value.
export SharedBytes.FetchSub64(&self, off: int, v: u64): u64 {
    return core.SharedBytesSub64(&self.c, off, v)
}

/// Sequentially consistent bitwise and on the 8-byte aligned u64 at `off`; returns the old value.
export SharedBytes.FetchAnd64(&self, off: int, v: u64): u64 {
    return core.SharedBytesAnd64(&self.c, off, v)
}

/// Sequentially consistent bitwise or on the 8-byte aligned u64 at `off`; returns the old value.
export SharedBytes.FetchOr64(&self, off: int, v: u64): u64 {
    return core.SharedBytesOr64(&self.c, off, v)
}

/// Sequentially consistent bitwise xor on the 8-byte aligned u64 at `off`; returns the old value.
export SharedBytes.FetchXor64(&self, off: int, v: u64): u64 {
    return core.SharedBytesXor64(&self.c, off, v)
}

/// Sequentially consistent compare-exchange on the 8-byte aligned u64 at `off`.
export SharedBytes.CompareExchange64(
    &self,
    off: int,
    expected: u64,
    replacement: u64,
): (ok: bool, value: u64) {
    old := core.SharedBytesCas64(&self.c, off, expected, replacement)
    return (ok: old == expected, value: old)
}

/// Copies `count` 8-byte aligned elements from `src` at `src_off` into `self` at `dst_off`,
/// handling overlapping ranges like memmove.
export SharedBytes.Copy64(&self, dst_off: int, src: &SharedBytes, src_off: int, count: int) {
    core.SharedBytesCopy64(&self.c, dst_off, &src.c, src_off, count)
}

/// Fills `count` 8-byte aligned elements at `dst_off` with `v`.
export SharedBytes.Fill64(&self, dst_off: int, v: u64, count: int) {
    core.SharedBytesFill64(&self.c, dst_off, v, count)
}
