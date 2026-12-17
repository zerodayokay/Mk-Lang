// Why: programs need a set that keeps its members in order, for sorted
// iteration, ranges, the least and greatest member, and the set operations
// in one ordered pass.
//
// What: BTreeSet (in an arena) with New, Add, Has, Remove, Take, Len, First,
// Last, Iter, Range, IsSubset, IsDisjoint, Union, Intersection, Difference
// and SymmetricDifference; BTreeSetIter walks one set, BTreeSetOpIter two at
// once.
//
// How: a set is btree.mk's Tree with zero-size values, so it shares the
// map's nodes, search, split and merge; Add is one descent that inserts or
// reports the member present. The four operations are lazy merges of the
// two sorted walks: each step compares the two current members and moves
// the smaller side, so a full walk is O(n + m) compares and allocates
// nothing. IsSubset and IsDisjoint are the same merge, stopping early.

import std.raw

/// An ordered set in an arena: Add, Has and Remove in O(log n), iteration
/// in ascending order, and the set operations in one merged pass. T needs
/// Ord. Its nodes live in the arena and are freed with it; a node emptied
/// by Remove is reused by a later Add. The arena frees the members
/// unconsumed, so the set holds no linear member: Add of one is E0701 at
/// the call. A HeapSet holds them.
export view struct BTreeSet[T: Ord] {
    t: Tree[T, [0]u8]
    alloc: &Alloc
}

// BTreeSetIter yields the members from node/idx and stops before end/eidx
// (end null: at the last member), as BTreeIter.
/// The members of a BTreeSet in ascending order, made by Iter and Range.
export view struct BTreeSetIter[T] {
    tree: &Tree[T, [0]u8]
    node: *BtNode[T, [0]u8]
    idx: int
    end: *BtNode[T, [0]u8]
    eidx: int
}

// BTreeSetOpIter walks a (an/ai) and b (bn/bi) in order at once; a null
// node is a walk at its end. op is one of the Bs constants below.
/// The members of one of the four operations on two ordered sets, in
/// ascending order, made by Union, Intersection, Difference and
/// SymmetricDifference. Both sets stay borrowed while it lives.
export view struct BTreeSetOpIter[T: Ord] {
    a: &Tree[T, [0]u8]
    b: &Tree[T, [0]u8]
    an: *BtNode[T, [0]u8]
    ai: int
    bn: *BtNode[T, [0]u8]
    bi: int
    op: int
}

// The operations of a BTreeSetOpIter: which side's members it yields when
// only a has one (A), only b (B), or both (Both).
const BsUnion = 0
const BsIntersection = 1
const BsDifference = 2
const BsSymmetric = 3

BsYieldsA(op: int): bool {
    return op != BsIntersection
}

BsYieldsB(op: int): bool {
    return op == BsUnion || op == BsSymmetric
}

BsYieldsBoth(op: int): bool {
    return op == BsUnion || op == BsIntersection
}

// BsNone is the zero-size value every member of a set's tree carries.
BsNone(): [0]u8 {
    return []
}

// SetTake takes x's member out of t: none when it is absent.
SetTake[T: Ord](t: mut Tree[T, [0]u8], x: &T): ?T {
    at := TreeLocate(&*t, x)
    if !at.found {
        return none
    }
    e := TreeTakeAt(t, at.node, at.idx)
    BtEntry(k, v) := e
    Drop(v)
    return some(k)
}

// SetLast is the greatest member's place; null when t is empty.
SetLast[T](t: &Tree[T, [0]u8]): BtPos[T, [0]u8] {
    var n := t.root
    if raw.IsNull(n) {
        return BtPos[T, [0]u8](node: n, idx: 0)
    }
    for !BtIsLeaf(n) {
        n = BtEdge(n, BtLen(n))
    }
    return BtPos[T, [0]u8](node: n, idx: BtLen(n) - 1)
}

// SetAt is the member at p, which is not null. `from t` as for TreeGet.
SetAt[T](t: &Tree[T, [0]u8], p: BtPos[T, [0]u8]): &T from t {
    return SlotRef(BtKeys(p.node), p.idx)
}

SetFirst[T](t: &Tree[T, [0]u8]): ?&T from t {
    p := TreeFirst(t)
    if raw.IsNull(p.node) {
        return none
    }
    return some(SetAt(t, p))
}

SetLastRef[T](t: &Tree[T, [0]u8]): ?&T from t {
    p := SetLast(t)
    if raw.IsNull(p.node) {
        return none
    }
    return some(SetAt(t, p))
}

SetIter[T](t: &Tree[T, [0]u8]): BTreeSetIter[T] {
    s := TreeFirst(t)
    z := raw.Null[BtNode[T, [0]u8]]()
    return BTreeSetIter[T](tree: t, node: s.node, idx: 0, end: z, eidx: 0)
}

// [lo, hi): empty unless lo < hi.
SetRange[T: Ord](t: &Tree[T, [0]u8], lo: &T, hi: &T): BTreeSetIter[T] from t {
    z := raw.Null[BtNode[T, [0]u8]]()
    if !lo.Less(hi) {
        return BTreeSetIter[T](tree: t, node: z, idx: 0, end: z, eidx: 0)
    }
    s := TreeLower(t, lo)
    e := TreeLower(t, hi)
    return BTreeSetIter[T](tree: t, node: s.node, idx: s.idx, end: e.node, eidx: e.idx)
}

SetOps[T: Ord](a: &Tree[T, [0]u8], b: &Tree[T, [0]u8], op: int): BTreeSetOpIter[T] from a, b {
    sa := TreeFirst(a)
    sb := TreeFirst(b)
    return BTreeSetOpIter[T](a, b, an: sa.node, ai: 0, bn: sb.node, bi: 0, op)
}

// SetStep is the place after p, null past the last member.
SetStep[T](p: BtPos[T, [0]u8]): BtPos[T, [0]u8] {
    return BtStep(p.node, p.idx)
}

// SetSubset is whether every member of a is one of b: one merged walk that
// stops at the first member of a that b lacks.
SetSubset[T: Ord](a: &Tree[T, [0]u8], b: &Tree[T, [0]u8]): bool {
    if a.n > b.n {
        return false
    }
    var p := TreeFirst(a)
    var q := TreeFirst(b)
    for !raw.IsNull(p.node) {
        if raw.IsNull(q.node) {
            return false
        }
        x := SlotRef(BtKeys(p.node), p.idx)
        y := SlotRef(BtKeys(q.node), q.idx)
        if x.Less(y) {
            return false
        }
        if !y.Less(x) {
            p = SetStep(p)
        }
        q = SetStep(q)
    }
    return true
}

// SetDisjoint is whether a and b share no member: one merged walk that
// stops at the first shared one.
SetDisjoint[T: Ord](a: &Tree[T, [0]u8], b: &Tree[T, [0]u8]): bool {
    var p := TreeFirst(a)
    var q := TreeFirst(b)
    for !raw.IsNull(p.node) && !raw.IsNull(q.node) {
        x := SlotRef(BtKeys(p.node), p.idx)
        y := SlotRef(BtKeys(q.node), q.idx)
        if x.Less(y) {
            p = SetStep(p)
        } else if y.Less(x) {
            q = SetStep(q)
        } else {
            return false
        }
    }
    return true
}

/// An empty BTreeSet in a. O(1); allocates nothing until the first Add.
export BTreeSet[T].New(a: &Arena): BTreeSet[T] {
    return BTreeSet[T](t: EmptyTree[T, [0]u8](), alloc: a.Alloc())
}

/// Adds x and returns true when it was not a member. When it was, the
/// stored member stays and x is dropped. A call with a linear T is E0701,
/// since the arena would free the member unconsumed; the diagnostic names
/// HeapSet. Fails with
/// OutOfMemory when a node split needs a node the arena cannot give; the
/// nodes are allocated before anything moves, so x is then not consumed
/// and the set is unchanged. O(log n) nodes and O(B log n) compares;
/// allocates at most one node per level.
export BTreeSet[T].Add(mut self, x: T into self): OutOfMemory!bool {
    if raw.IsLinear[T]() {
        raw.Fail(8, "BTreeSet.Add of a linear member")
    }
    at := TreeLocate(&self.t, &x)
    if at.found {
        Drop(x)
        return false
    }
    need := TreeNeed(at.node)
    if TreeShort(&self.t, need) {
        if !TreeReserve(mut self.t, self.alloc, need, false) {
            fail OutOfMemory
        }
    }
    TreeInsert(mut self.t, at.node, at.idx, x, BsNone())
    return true
}

/// Whether x is a member. O(log n).
export BTreeSet[T].Has(&self, x: &T): bool {
    return TreeLocate(&self.t, x).found
}

/// Removes x and returns whether it was a member; the stored member is
/// dropped, so a call with a linear T is E0701. O(log n); it allocates
/// nothing, and a node it empties is kept for the next split.
export BTreeSet[T].Remove(mut self, x: &T): bool {
    m := SetTake(mut self.t, x) else return false
    Drop(m)
    return true
}

/// Removes x's member and returns it; none when x is not a member.
/// O(log n); it allocates nothing.
export BTreeSet[T].Take(mut self, x: &T): ?T {
    return SetTake(mut self.t, x)
}

/// The number of members. O(1).
export BTreeSet[T].Len(&self): int {
    return self.t.n
}

/// The least member; none when the set is empty. O(log n).
export BTreeSet[T].First(&self): ?&T from self {
    return SetFirst(&self.t)
}

/// The greatest member; none when the set is empty. O(log n).
export BTreeSet[T].Last(&self): ?&T from self {
    return SetLastRef(&self.t)
}

/// Every member in ascending order. O(log n) to start, O(1) amortized a
/// step.
export BTreeSet[T].Iter(&self): BTreeSetIter[T] {
    return SetIter(&self.t)
}

/// The members x with lo <= x < hi in ascending order. Empty unless
/// lo < hi. O(log n) to start, then O(1) amortized a step.
export BTreeSet[T].Range(&self, lo: &T, hi: &T): BTreeSetIter[T] from self {
    return SetRange(&self.t, lo, hi)
}

/// Whether every member of self is a member of other. O(n + m) compares,
/// stopping at the first member other lacks; false at once when self has
/// more members.
export BTreeSet[T].IsSubset(&self, other: &BTreeSet[T]): bool {
    return SetSubset(&self.t, &other.t)
}

/// Whether self and other share no member. O(n + m) compares, stopping at
/// the first shared member.
export BTreeSet[T].IsDisjoint(&self, other: &BTreeSet[T]): bool {
    return SetDisjoint(&self.t, &other.t)
}

/// The members of self or other, each once, in ascending order; a member
/// of both is yielded from self. Lazy: O(n + m) compares for the whole
/// walk, and it allocates nothing.
export BTreeSet[T].Union(&self, other: &BTreeSet[T]): BTreeSetOpIter[T] from self, other {
    return SetOps(&self.t, &other.t, BsUnion)
}

/// The members of both self and other, in ascending order, yielded from
/// self. Lazy, as Union.
export BTreeSet[T].Intersection(&self, other: &BTreeSet[T]): BTreeSetOpIter[T] from self, other {
    return SetOps(&self.t, &other.t, BsIntersection)
}

/// The members of self that are not members of other, in ascending order.
/// Lazy, as Union.
export BTreeSet[T].Difference(&self, other: &BTreeSet[T]): BTreeSetOpIter[T] from self, other {
    return SetOps(&self.t, &other.t, BsDifference)
}

/// The members of exactly one of self and other, in ascending order. Lazy,
/// as Union.
export BTreeSet[T].SymmetricDifference(
    &self,
    other: &BTreeSet[T],
): BTreeSetOpIter[T] from self, other {
    return SetOps(&self.t, &other.t, BsSymmetric)
}

/// The next member, or none after the last. O(1) amortized.
export BTreeSetIter[T].Next(mut self): ?&T from self.tree {
    n := self.node
    if raw.IsNull(n) || (raw.Same(n, self.end) && self.idx == self.eidx) {
        self.node = raw.Null[BtNode[T, [0]u8]]()
        return none
    }
    i := self.idx
    s := BtStep(n, i)
    self.node = s.node
    self.idx = s.idx
    return some(SlotRef(BtKeys(n), i))
}

/// The next member of the operation, or none after the last. O(1)
/// amortized a member of either set it passes.
export BTreeSetOpIter[T].Next(mut self): ?&T from self.a, self.b {
    for {
        an := self.an
        bn := self.bn
        if raw.IsNull(an) {
            if raw.IsNull(bn) || !BsYieldsB(self.op) {
                self.bn = raw.Null[BtNode[T, [0]u8]]()
                return none
            }
            bi := self.bi
            s := BtStep(bn, bi)
            self.bn = s.node
            self.bi = s.idx
            return some(SlotRef(BtKeys(bn), bi))
        }
        ai := self.ai
        x := SlotRef(BtKeys(an), ai)
        if raw.IsNull(bn) {
            if !BsYieldsA(self.op) {
                self.an = bn
                return none
            }
            s := BtStep(an, ai)
            self.an = s.node
            self.ai = s.idx
            return some(x)
        }
        bi := self.bi
        y := SlotRef(BtKeys(bn), bi)
        if x.Less(y) {
            s := BtStep(an, ai)
            self.an = s.node
            self.ai = s.idx
            if BsYieldsA(self.op) {
                return some(x)
            }
        } else if y.Less(x) {
            s := BtStep(bn, bi)
            self.bn = s.node
            self.bi = s.idx
            if BsYieldsB(self.op) {
                return some(y)
            }
        } else {
            s := BtStep(an, ai)
            self.an = s.node
            self.ai = s.idx
            u := BtStep(bn, bi)
            self.bn = u.node
            self.bi = u.idx
            if BsYieldsBoth(self.op) {
                return some(x)
            }
        }
    }
}
