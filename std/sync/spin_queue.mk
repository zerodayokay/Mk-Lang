// Why: multi-producer queues shared across Mk tasks and foreign OS threads
// need a safe, non-suspending FIFO queue that works without `Io` and without
// requiring callers to write `unsafe` ring-buffer code.
//
// What: linear view struct SpinQueue[T: Send] with New, Push, Pop, Len,
// IsEmpty, CloseEach, and Close.
//
// How: protects a power-of-two ring buffer allocated from `&Heap` behind
// `std.atomic.Spin[SpinQueueRing]`. Storing plain integer/address fields inside
// `SpinQueueRing` keeps `SpinQueue[T]` automatically `Send + Share` when
// `T: Send`.

import std.atomic
import std.raw

const SpinQueueMinCap: int = 4
const SpinQueueMaxBytes: int = 0x3FFF_FFFF_FFFF_FFFF
const SpinQueueZstCap: int = 0x4000_0000_0000_0000

struct SpinQueueRing {
    buf_addr: uint
    head: int
    len: int
    cap: int
}

/// A thread-safe, non-suspending FIFO queue usable from both Mk tasks and
/// foreign OS threads without `Io`. Backed by a power-of-two ring buffer on
/// `&Heap` guarded by a spinlock. Linear: end with `Close` (when empty) or
/// `CloseEach` (to drain remaining items). Automatically `Send` and `Share`
/// when `T: Send`.
export linear view struct SpinQueue[T: Send] {
    heap: &Heap
    inner: atomic.Spin[SpinQueueRing]
}

SpinQueueResize[T](r: mut SpinQueueRing, a: &Alloc, new_cap: int): OutOfMemory!void {
    elem_size := SizeOf[T]()
    elem_align := AlignOf[T]()
    if new_cap > 0 && elem_size == 0 {
        if r.cap >= SpinQueueZstCap {
            fail OutOfMemory
        }
        r.cap = SpinQueueZstCap
        return
    }
    if new_cap > 0 && (new_cap <= r.cap || new_cap > SpinQueueMaxBytes / elem_size) {
        fail OutOfMemory
    }
    new_bytes := new_cap * elem_size
    old_bytes := r.cap * elem_size
    unsafe "caller holds SpinQueue.inner lock or exclusive Close ownership; ring slots hold live T values moved bitwise once on growth and freed once on shrink-to-zero" {
        if new_cap == 0 {
            if r.buf_addr != 0 && old_bytes > 0 {
                a.FreeBytes(raw.FromAddr[u8](r.buf_addr), old_bytes, elem_align)
            }
            r.buf_addr = 0
            r.head = 0
            r.cap = 0
            return
        }
        new_p := a.Bytes(new_bytes, elem_align)
        if raw.IsNull(new_p) {
            fail OutOfMemory
        }
        if r.len > 0 && r.buf_addr != 0 {
            old_p := raw.FromAddr[u8](r.buf_addr)
            first := if r.head + r.len <= r.cap { r.len } else { r.cap - r.head }
            first_bytes := first * elem_size
            raw.Copy[u8](new_p, raw.Offset(old_p, r.head * elem_size), first_bytes)
            second := r.len - first
            if second > 0 {
                raw.Copy[u8](raw.Offset(new_p, first_bytes), old_p, second * elem_size)
            }
        }
        if r.buf_addr != 0 && old_bytes > 0 {
            a.FreeBytes(raw.FromAddr[u8](r.buf_addr), old_bytes, elem_align)
        }
        r.buf_addr = raw.Addr(new_p)
        r.head = 0
        r.cap = new_cap
    }
}

SpinQueueWriteSlot[T](r: mut SpinQueueRing, item: T) {
    slot_idx := (r.head + r.len) & (r.cap - 1)
    r.len += 1
    unsafe "caller holds SpinQueue.inner lock exclusively and slot_idx < r.cap addresses an uninitialized AlignOf[T]()-aligned slot" {
        if SizeOf[T]() > 0 {
            slot := raw.Offset(raw.FromAddr[T](r.buf_addr), slot_idx)
            raw.Write[T](slot, item)
        } else {
            raw.Forget[T](item)
        }
    }
}

SpinQueueReadSlot[T](r: mut SpinQueueRing): T {
    idx := r.head
    r.head = (r.head + 1) & (r.cap - 1)
    r.len -= 1
    unsafe "caller holds SpinQueue.inner lock or exclusive CloseEach ownership and idx < r.cap held one initialized T value" {
        if SizeOf[T]() > 0 {
            slot := raw.Offset(raw.FromAddr[T](r.buf_addr), idx)
            return raw.Read[T](slot)
        }
        return raw.Read[T](raw.FromAddr[T](Cast[uint](AlignOf[T]())))
    }
}

/// Creates an empty `SpinQueue[T]` backed by process heap `h`.
/// O(1); allocates nothing until the first `Push`.
export SpinQueue[T].New(h: &Heap): OutOfMemory!SpinQueue[T] {
    return SpinQueue[T](
        heap: h,
        inner: atomic.Spin[SpinQueueRing].New(SpinQueueRing(buf_addr: 0, head: 0, len: 0, cap: 0)),
    )
}

/// Appends `item` to the tail of the queue in amortized O(1) time without
/// suspending. On `OutOfMemory`, the queue is unchanged and the caller keeps
/// ownership of `item`.
export SpinQueue[T].Push(&self, item: T into self): OutOfMemory!void {
    var g := self.inner.Lock()
    defer g.Unlock()
    r := g.Mut()
    if r.len == r.cap {
        next_cap := if r.cap == 0 { SpinQueueMinCap } else { r.cap * 2 }
        try SpinQueueResize[T](r, self.heap.Alloc(), next_cap)
    }
    SpinQueueWriteSlot[T](r, item)
}

/// Removes and returns the oldest item in FIFO order, or `none` when empty.
/// Never suspends. O(1); allocates nothing.
export SpinQueue[T].Pop(&self): ?T {
    var g := self.inner.Lock()
    defer g.Unlock()
    r := g.Mut()
    if r.len == 0 {
        return none
    }
    return some(SpinQueueReadSlot[T](r))
}

/// Returns the number of queued items currently held in the queue. O(1).
export SpinQueue[T].Len(&self): int {
    var g := self.inner.Lock()
    defer g.Unlock()
    return g.Ref().len
}

/// Reports whether the queue currently holds no items. O(1).
export SpinQueue[T].IsEmpty(&self): bool {
    return self.Len() == 0
}

/// Drains every remaining item through `release` in FIFO order and frees the
/// ring buffer.
export SpinQueue[T].CloseEach(self, const release: fn(T)) {
    SpinQueue(heap, inner) := self
    var r := inner.Into()
    for r.len > 0 {
        release(SpinQueueReadSlot[T](mut r))
    }
    SpinQueueResize[T](mut r, heap.Alloc(), 0) else {}
}

/// Frees an empty queue's ring buffer; panics (code 8) if items remain.
/// Use `CloseEach` when items may still be queued.
export SpinQueue[T].Close(self) {
    SpinQueue(heap, inner) := self
    var r := inner.Into()
    if r.len != 0 {
        raw.Fail(8, "sync.SpinQueue.Close: queue is not empty; use CloseEach")
    }
    SpinQueueResize[T](mut r, heap.Alloc(), 0) else {}
}
