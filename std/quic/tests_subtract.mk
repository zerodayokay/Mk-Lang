// Why: removing acknowledged bytes can split a lost range, shift later
// ranges or leave a suffix for another cut. No cut may skip that suffix.
//
// What: tests of SubtractAcked and the position returned by SubtractFrom.
//
// How: enumerate every pair of six-byte masks, cross a growth boundary
// under a strict byte limit and check the resume position in a long list.

import std.mem

// A bit stands for one byte above base. Coalesce adjacent bytes as the
// sender does on arrival, independently of how the cuts are applied.
TSubFill(a: &Alloc, list: mut HeapList[ByteRange], base: u64, mask: int): OutOfMemory!void {
    list.Clear()
    for i in 0..6 {
        if mask & (1 << i) != 0 {
            lo := base + Cast[u64](i)
            try MergeRange(a, list, lo, lo + 1)
        }
    }
}

TSubMask(list: &HeapList[ByteRange], base: u64): int {
    var mask := 0
    for i, r in list.Items() {
        Assert(r.lo >= base && r.lo < r.hi && r.hi <= base + 6)
        Assert(i == 0 || list[i - 1].hi < r.lo)
        for j in Cast[int](r.lo - base)..Cast[int](r.hi - base) {
            mask |= 1 << j
        }
    }
    return mask
}

test "lost range subtraction agrees with all six-byte masks without growth" (sys: &System) {
    f := mem.Failing.NewFrom(sys.heap.Alloc(), 2)
    a := f.Alloc()
    var lost := try HeapList[ByteRange].WithCapacity(a, 3)
    defer lost.Free(a)
    var acked := try HeapList[ByteRange].WithCapacity(a, 3)
    defer acked.Free(a)
    for base in [u64(0), MaxOffset - 6] {
        for cuts in 0..64 {
            try TSubFill(a, mut acked, base, cuts)
            for bits in 0..64 {
                try TSubFill(a, mut lost, base, bits)
                try SubtractAcked(a, mut lost, acked.Items())
                Assert(TSubMask(&lost, base) == bits & ~cuts)
            }
        }
    }
    Assert(f.Requests() == 2)
}

// Leave no room for either an in-place resize or a replacement allocation.
TSubRefuse(a: &Alloc, lost: mut HeapList[ByteRange], cuts: []ByteRange): OutOfMemory!void {
    held := try HeapList[ByteRange].WithCapacity(a, 16)
    defer held.Free(a)
    for _ in 0..2 {
        var refused := false
        SubtractAcked(a, lost, cuts) else { refused = true }
        Assert(refused && lost.Cap() == 1 && lost.Len() == 1)
        Assert(lost[0].lo == 1 && lost[0].hi == 6)
    }
}

test "lost range split refusal keeps earlier cuts and permits a full retry" (sys: &System) {
    lim := mem.Limit.New(sys.heap.Alloc(), 17 * SizeOf[ByteRange]())
    a := lim.Alloc()
    var lost := try HeapList[ByteRange].WithCapacity(a, 1)
    onerr lost.Free(a)
    try lost.Push(a, ByteRange(lo: 0, hi: 6))
    cuts := [ByteRange(lo: 0, hi: 1), ByteRange(lo: 2, hi: 3), ByteRange(lo: 4, hi: 5)]
    try TSubRefuse(a, mut lost, cuts[..])
    try SubtractAcked(a, mut lost, cuts[..])
    Assert(TSubMask(&lost, 0) == 42)
    lost.Free(a)
    Assert(lim.Bytes() == 0)
}

test "lost range subtraction advances past each completed interval" (sys: &System) {
    a := sys.heap.Alloc()
    var lost := HeapList[ByteRange].New(a)
    defer lost.Free(a)
    for i in 0..128 {
        lo := Cast[u64](i * 2)
        try lost.Push(a, ByteRange(lo, hi: lo + 1))
    }
    var start := 0
    for i in 0..128 {
        lo := Cast[u64](i * 2 + 1)
        start = try SubtractFrom(a, mut lost, start, lo, lo + 1)
        Assert(start == i + 1)
    }
    Assert(lost.Len() == 128)
}
