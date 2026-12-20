// Why: a stack bound for a caller of a generic sort must include the
// comparator and every function it reaches.
// What: TestQuery_StackConstCallbacks checks forwarding and dynamic calls.
// How: query roots of a shared graph separately. Include two comparators,
// a callback cycle, a capturing literal and an unknown caller.

package driver

import "testing"

const stackCallbacks = `export SortWords(xs: mut []u64) {
    xs.Sort(fn(x: &u64, y: &u64): bool { return *x < *y })
}

export struct Row {
    export key: u64
    export tag: u64
    export aux: u64
}

export SortRows(xs: mut []Row) {
    xs.Sort(fn(x: &Row, y: &Row): bool { return x.key < y.key })
}

Leaf(n: u64): u64 {
    return n
}

ByValue(x: &u64, y: &u64): bool {
    return Leaf(*x) < *y
}

export Both(xs: mut []u64) {
    xs.Sort(ByValue)
    xs.Sort(fn(x: &u64, y: &u64): bool { return *x > *y })
}

Recur(x: &u64, y: &u64): bool {
    return Recur(x, y)
}

export RecursiveSort(xs: mut []u64) {
    xs.Sort(ByValue)
    xs.Sort(Recur)
}

export Capture(xs: mut []u64, mask: u64) {
    xs.Sort(fn(x: &u64, y: &u64): bool { return (*x ^ mask) < (*y ^ mask) })
}

Call(const f: fn()) {
    f()
}

Forward(const f: fn()) {
    Call(f)
}

A() {}

B() { A() }

export Known() {
    Forward(A)
    Forward(B)
}

export Unknown(const f: fn()) {
    Forward(A)
    Forward(f)
}

export Cycle() {
    Forward(A)
    Forward(Cycle)
}

export Dynamic(f: fn()) {
    f()
}

export Inside(f: fn()) {
    Forward(fn() { f() })
}
`

func TestQuery_StackConstCallbacks(t *testing.T) {
	t.Parallel()
	dir := testPkg(t, map[string]string{"q.mk": stackCallbacks})
	for _, name := range []string{"SortWords", "SortRows", "Both", "Capture"} {
		answerHas(t, queryOne(t, dir, "stack", name), "bounded: no recursion and no indirect call", name+" -> Slice.Sort -> Pdq")
	}
	answerHas(t, queryOne(t, dir, "stack", "RecursiveSort"), "no static bound: recursion Recur -> Recur")
	answerHas(t, queryOne(t, dir, "stack", "Known"), "bounded: no recursion", "5 frame(s): Known -> Forward -> Call -> B -> A")
	answerHas(t, queryOne(t, dir, "stack", "Cycle"), "no static bound: recursion Cycle -> Forward -> Call -> Cycle")
	for _, name := range []string{"Unknown", "Call", "Dynamic", "Inside"} {
		answerHas(t, queryOne(t, dir, "stack", name), "no static bound: 1 indirect call(s)")
	}
}
