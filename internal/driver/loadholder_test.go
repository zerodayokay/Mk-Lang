// Why: a borrow of one field of a struct keeps every loan the struct holds,
// so an operand that reads what one of those loans covers must be read before
// the borrow is formed (doc/memory.md, R13), whichever of the two is written
// or declared first.
// What: TestHolderBorrowMatchesLocal, every kind of holder times every borrow
// of its own fields, every form that takes the borrow beside a value, and
// every value the holder's loan covers or may be mistaken to cover.
// How: comparePairs (loadorder_test.go) checks each form direct and with the
// value in a local, plain and with the holder's loan used again.

package driver

import (
	"strings"
	"testing"
)

const loadHolderPrelude = `struct Sink {
    count: int
    total: int
    arr: [3]int
}

struct ByMut {
    out: mut Sink
    n: int
    buf: [4]int
}

struct ByRef {
    out: &Sink
    n: int
    buf: [4]int
}

struct ByInt {
    out: mut int
    n: int
    buf: [4]int
}

struct BySlice {
    out: []int
    n: int
    buf: [4]int
}

struct One[T] {
    r: T
    b: int
}

struct Two[T] {
    b: int
    r: T
}

enum Var {
    M(r: mut int, b: int)
    R(r: &int, b: int)
}

struct Count {
    n: int
}

Count.Add(mut self, k: int) {
    self.n += k
}

Count.Get(&self, k: int): int {
    return self.n + k
}

struct Outer {
    out: mut int
    c: Count
}

Mut(x: mut int, k: int) {
    *x += k
}

MutLast(k: int, x: mut int) {
    *x += k
}

Ref(x: &int, k: int) {
    UseInt(*x + k)
}

MutSlice(x: mut []int, k: int) {
    x[0] += k
}

Slice(x: []int, k: int) {
    UseInt(x[0] + k)
}

struct ListOne {
    r: []int
    b: int
}

struct ListTwo {
    b: int
    r: []int
}

UseInt(x: int) {
    Assert(x > -9)
}

`

func TestHolderBorrowMatchesLocal(t *testing.T) {
	t.Parallel()
	holders := []struct {
		setup, again string
		values       []string
	}{
		{"var w := ByMut(out: mut s, n: 1, buf: [1; 4])", "w.out.total = 1", []string{"s.count", "s.arr[1]", "s.arr[z]"}},
		{"var w := ByRef(out: &s, n: 1, buf: [1; 4])", "UseInt(w.out.total)", []string{"s.count", "s.arr[z]"}},
		{"var w := ByInt(out: mut m, n: 1, buf: [1; 4])", "*w.out = 1", []string{"m"}},
		{"var w := ByInt(out: mut s.count, n: 1, buf: [1; 4])", "*w.out = 1", []string{"s.count", "s.total", "s.arr[z]"}},
		{"var w := BySlice(out: s.arr[..], n: 1, buf: [1; 4])", "UseInt(w.out[0])", []string{"s.count", "s.arr[z]"}},
	}
	literals := func(s string, enum string) []string {
		out := []string{"l := One(r: ^, b: @)", "l := One(b: @, r: ^)", "l := Two(r: ^, b: @)", "l := Two(b: @, r: ^)",
			"l := (r: ^, b: @)", "l := (b: @, r: ^)"}
		if enum != "" {
			out = append(out, "l := "+enum+"(r: ^, b: @)", "l := "+enum+"(b: @, r: ^)")
		}
		for i := range out {
			out[i] += "\n    " + s
		}
		return out
	}
	borrows := []struct{ places, forms []string }{
		{[]string{"mut w.n", "mut w.buf[1]", "mut w.buf[z]"}, append(literals("_ = l", "Var.M"), "Mut(^, @)", "MutLast(@, ^)")},
		{[]string{"&w.n", "&w.buf[z]"}, append(literals("_ = l", "Var.R"), "Ref(^, @)")},
		{[]string{"mut w.buf[..]", "mut w.buf[z..]"}, append(literals("_ = l", ""), "MutSlice(^, @)")},
		{[]string{"&w.buf", "w.buf[..]"}, []string{"Slice(^, @)", "l := ListOne(r: ^, b: @)\n    _ = l", "l := ListOne(b: @, r: ^)\n    _ = l",
			"l := ListTwo(r: ^, b: @)\n    _ = l", "l := ListTwo(b: @, r: ^)\n    _ = l"}},
	}
	var pairs []loadPair
	add := func(setup, form, value, again string) {
		for _, u := range []string{"", "\n    " + again} {
			local := "e := " + value + "\n    " + strings.ReplaceAll(form, "@", "e")
			if v := strings.Index(form, "w.buf[..]"); v > 0 && !strings.Contains(form, "mut ") && v < strings.Index(form, "@") {
				// An ordinary value written first is read first.
				local = "f := w.buf[..]\n    e := " + value + "\n    " + strings.NewReplacer("w.buf[..]", "f", "@", "e").Replace(form)
			}
			pairs = append(pairs, loadPair{setup, strings.ReplaceAll(form, "@", value) + u, local + u})
		}
	}
	for _, h := range holders {
		for _, b := range borrows {
			for _, p := range b.places {
				for _, f := range b.forms {
					for _, v := range h.values {
						add(h.setup, strings.ReplaceAll(f, "^", p), v, h.again)
					}
				}
			}
		}
	}
	for _, f := range []string{"w.c.Add(@)", "UseInt(w.c.Get(@))", "w.c.n += @", "w.c = Count(n: @)"} {
		add("var w := Outer(out: mut m, c: Count(n: 1))", f, "m", "*w.out = 1")
	}
	comparePairs(t, loadHolderPrelude, `F%d() {
    var s := Sink(count: 5, total: 6, arr: [7, 8, 9])
    var m := 3
    m += 1
    z := m - 3
    s.total += m + z
    %s
    %s
}

`, pairs, 900, 250)
}
