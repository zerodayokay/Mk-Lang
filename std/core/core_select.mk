// Why: grouping a slice or finding its first few elements need not sort
// the whole slice or move an owned value out of it.
// What: Slice[T].Partition, SelectNth and TopK.
// How: two scans exchange misplaced elements. Selection follows one side
// of Sort's partition and skips ties, with a budget before heapsort. A
// small sorted prefix comes from a heap in the slice's own first slots.

/// Moves elements for which keep returns true before the others and
/// returns their count. Calls keep once per element, in unspecified order.
/// Unstable. O(n) time, at most n/2 swaps. Allocates nothing.
export Slice[T].Partition(mut self, const keep: fn(&T): bool): int {
    s := self.ItemsMut()
    var lo := 0
    var hi := s.Len()
    for lo < hi {
        if keep(&s[lo]) {
            lo += 1
            continue
        }
        // lo already failed the test. Stop before testing it twice.
        hi -= 1
        for lo < hi && !keep(&s[hi]) {
            hi -= 1
        }
        if lo == hi {
            break
        }
        SwapAt(s, lo, hi)
        lo += 1
    }
    return lo
}

/// Places the element of zero-based rank i by less at i. No earlier
/// element is greater and no later one is smaller. Returns false without
/// changing the slice when i is out of range, true otherwise. Unstable.
/// O(n) partition work, O(n log n) worst case including the fallback
/// sort. Allocates nothing.
export Slice[T].SelectNth(mut self, i: int, const less: fn(&T, &T): bool): bool {
    s := self.ItemsMut()
    if i < 0 || i >= s.Len() {
        return false
    }
    var lo := 0
    var hi := s.Len()
    var budget := hi
    for hi - lo > 3 {
        // Charge one unit per four elements, rounded up. Thus the sum of
        // partition lengths cannot exceed 4n, without computing 4n.
        cost := (hi - lo - 1) / 4 + 1
        if cost > budget {
            PdqHeapSort(s, lo, hi, less)
            return true
        }
        budget -= cost
        var hint := 0
        // A short range needs no sample. Picking its middle also avoids
        // insertion-sorting both sides of a small selection window.
        pivot := if hi - lo < 8 { lo + (hi - lo) / 2 } else { PdqPivot(s, lo, hi, mut hint, less) }
        var already := false
        mid := PdqPartition(s, lo, hi, pivot, hint == 1, mut already, less)
        if i < mid {
            hi = mid
        } else if i == mid {
            return true
        } else {
            // No element after mid is less than the pivot. Split off its
            // equals only when the requested rank is on this side.
            lo = PdqPartitionEqual(s, mid, hi, mid, less)
            if i < lo {
                return true
            }
        }
    }
    PdqInsertion(s, lo, hi, less)
    return true
}

/// Sorts the first k elements of the order given by less into the front
/// of the slice. Returns the length of that prefix, zero for k <= 0 and
/// Len() for k >= Len(). Keeps every other element in unspecified order.
/// Unstable. O(n log(k + 1)) worst case for positive k, O(1) otherwise.
/// Allocates nothing.
export Slice[T].TopK(mut self, k: int, const less: fn(&T, &T): bool): int {
    if k <= 0 {
        return 0
    }
    s := self.ItemsMut()
    n := s.Len()
    // At least half the slice is wanted. Sorting it once avoids draining
    // a heap that large. Subtract to avoid doubling k, which can exceed n.
    if k >= n - k {
        s.Sort(less)
        return if k < n { k } else { n }
    }
    // The worst of the k candidates is at the root. A better candidate
    // exchanges places with it, leaving the displaced value in the tail.
    PdqBuildHeap(s, 0, k, less)
    for i in k..n {
        if less(&s[i], &s[0]) {
            SwapAt(s, i, 0)
            PdqSiftDown(s, 0, k, 0, less)
        }
    }
    PdqDrainHeap(s, 0, k, less)
    return k
}
