// Why: ordered keys have no general successor, and even integers run out.
// What: Bound, RangeInclusive and RangeBounds on BTree and HeapBTree, with
// their mutable forms.
// How: resolve both endpoints to node positions before iteration. A strict
// lower bound and an inclusive upper bound step past an exact match. The
// iterator borrows only the tree and does no further key comparisons.

import std.raw

/// One end of a B-tree range. Included keeps an equal key, Excluded skips
/// it and Unbounded leaves that end open. The key is borrowed only while
/// the range is constructed.
export enum Bound[K] {
    Unbounded
    Included(key: &K)
    Excluded(key: &K)
}

Bound[K].Parts(self): (key: ?&K, included: bool) from self {
    return match self {
        .Unbounded { (key: none, included: false) }
        .Included(key) { (key: some(key), included: true) }
        .Excluded(key) { (key: some(key), included: false) }
    }
}

// The first key >= k, or > k when after is set. An exact match can be in
// an internal node, so advancing may require descending its right subtree.
TreeSeek[K: Ord, V](t: &Tree[K, V], k: &K, after: bool): BtPos[K, V] {
    p := TreeLocate(t, k)
    if p.found && after {
        return BtStep(p.node, p.idx)
    }
    if p.found || raw.IsNull(p.node) {
        return BtPos[K, V](node: p.node, idx: p.idx)
    }
    return BtSettle(p.node, p.idx)
}

// Every walk runs from start up to but excluding end. Inverted bounds
// must be rejected before seeking, since a walk cannot reach an earlier
// end. Equal bounds include a key only when both ends include it.
TreeSpan[K: Ord, V](
    t: &Tree[K, V],
    lo: Bound[K],
    hi: Bound[K],
): (start: BtPos[K, V], end: BtPos[K, V]) {
    l := lo.Parts()
    h := hi.Parts()
    if a := l.key {
        if b := h.key {
            empty := if l.included && h.included { b.Less(a) } else { !a.Less(b) }
            if empty {
                return Zero()
            }
        }
    }
    start := if a := l.key { TreeSeek(t, a, !l.included) } else { TreeFirst(t) }
    end := if b := h.key { TreeSeek(t, b, h.included) } else { Zero[BtPos[K, V]]() }
    return (start, end)
}

TreeRange[K: Ord, V](t: &Tree[K, V], lo: Bound[K], hi: Bound[K]): BTreeIter[K, V] from t {
    (start, end) := TreeSpan(t, lo, hi)
    return BTreeIter[K, V](tree: t, node: start.node, idx: start.idx, end: end.node, eidx: end.idx)
}

TreeRangeMut[K: Ord, V](t: mut Tree[K, V], lo: Bound[K], hi: Bound[K]): BTreeIterMut[K, V] from t {
    (start, end) := TreeSpan(&*t, lo, hi)
    return BTreeIterMut[K, V](
        tree: raw.OfMut(t),
        node: start.node,
        idx: start.idx,
        end: end.node,
        eidx: end.idx,
        mk: [],
        mv: [],
    )
}

/// Borrows entries with lo <= key <= hi in ascending order. Equal ends
/// select one key if present. Inverted ends yield nothing. O(log n) to
/// start, O(1) amortized per step, no allocation.
export BTree[K, V].RangeInclusive(&self, lo: &K, hi: &K): BTreeIter[K, V] from self {
    return self.RangeBounds(Bound.Included(key: lo), Bound.Included(key: hi))
}

/// As RangeInclusive with mutable values and shared keys. O(log n) to
/// start, O(1) amortized per step, no allocation.
export BTree[K, V].RangeInclusiveMut(mut self, lo: &K, hi: &K): BTreeIterMut[K, V] from self {
    return self.RangeBoundsMut(Bound.Included(key: lo), Bound.Included(key: hi))
}

/// Borrows entries between lo and hi in ascending order. Each end may be
/// Included, Excluded or Unbounded. Inverted ends yield nothing and equal
/// ends require both Included. The iterator borrows only the tree.
/// O(log n) to start, O(1) amortized per step, no allocation.
export BTree[K, V].RangeBounds(&self, lo: Bound[K], hi: Bound[K]): BTreeIter[K, V] from self {
    return TreeRange(&self.t, lo, hi)
}

/// As RangeBounds with mutable values and shared keys. O(log n) to
/// start, O(1) amortized per step, no allocation.
export BTree[K, V].RangeBoundsMut(
    mut self,
    lo: Bound[K],
    hi: Bound[K],
): BTreeIterMut[K, V] from self {
    return TreeRangeMut(mut self.t, lo, hi)
}

/// Borrows entries with lo <= key <= hi as BTree.RangeInclusive.
/// O(log n) to start, O(1) amortized per step, no allocation.
export HeapBTree[K, V].RangeInclusive(&self, lo: &K, hi: &K): BTreeIter[K, V] from self {
    return self.RangeBounds(Bound.Included(key: lo), Bound.Included(key: hi))
}

/// As RangeInclusive with mutable values and shared keys. O(log n) to
/// start, O(1) amortized per step, no allocation.
export HeapBTree[K, V].RangeInclusiveMut(mut self, lo: &K, hi: &K): BTreeIterMut[K, V] from self {
    return self.RangeBoundsMut(Bound.Included(key: lo), Bound.Included(key: hi))
}

/// Borrows entries in ascending order as BTree.RangeBounds. The iterator
/// borrows only the tree. O(log n) to start, O(1) amortized per step,
/// no allocation.
export HeapBTree[K, V].RangeBounds(&self, lo: Bound[K], hi: Bound[K]): BTreeIter[K, V] from self {
    return TreeRange(&self.t, lo, hi)
}

/// As RangeBounds with mutable values and shared keys. O(log n) to
/// start, O(1) amortized per step, no allocation.
export HeapBTree[K, V].RangeBoundsMut(
    mut self,
    lo: Bound[K],
    hi: Bound[K],
): BTreeIterMut[K, V] from self {
    return TreeRangeMut(mut self.t, lo, hi)
}
