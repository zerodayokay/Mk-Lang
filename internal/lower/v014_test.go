// Why: v0.14.0 adds six front-end features that must lower to valid, sound
// MIR matching Mk's evaluation order, ownership and cleanup semantics: field
// initialization shorthand, partial zero-fill (`..zero`) and `Zero[T]()`,
// expected-type-directed explicit reborrowing, partial destructuring and
// non-linear `takeWhole` / `takeVariant`, mutable and destructuring
// `BindCond` / `InHead` forms, bare `else` control-transfer branches, and
// `mir.RvZero` handling in MIR cleanup and range passes.
//
// What: TestV014FieldShorthand, TestV014ZeroAndRestZero,
// TestV014ExplicitReborrow, TestV014PartialDestructureAndTakeWhole,
// TestV014BindCondAndInHead, TestV014BareElseBranches and
// TestV014RvZeroPasses.
//
// How: lowers Mk source through the front end with `mir.Validate` enabled,
// inspects MIR invariants and equivalence against explicit deref/slice forms,
// runs `CleanMIR` and range analysis, and executes programs via `eval`.

package lower

import (
	"encoding/binary"
	"strings"
	"testing"

	"mk/internal/ast"
	"mk/internal/eval"
	"mk/internal/mir"
	"mk/internal/source"
	"mk/internal/types"
)

func evalConst(t *testing.T, l *lowered, name string) *types.ConstValue {
	t.Helper()
	p := &evalProg{l: l, byItem: map[types.ItemID]string{}}
	var target types.ItemID
	for _, id := range l.b.m.Units() {
		k := l.b.key(id)
		p.byItem[id] = k
		if k == name {
			target = id
		}
	}
	if target == types.NoItem {
		t.Fatalf("no const item %q in %v", name, l.keys)
	}
	ev := eval.New(eval.Config{
		Types:    l.w.tab,
		Items:    l.w.items,
		Consts:   l.w.consts,
		Interner: l.w.in,
		Program:  p,
		Known:    *l.w.cfg.Known,
	})
	r := ev.Eval(&types.EvalRequest{
		What:   types.EvalConst,
		Item:   target,
		Fuel:   1 << 20,
		Stage:  types.StageBodies,
		Module: l.b.id,
	})
	if r.Err != nil {
		t.Fatalf("eval const %s failed: %+v", name, r.Err)
	}
	return l.w.consts.Get(r.Value)
}

func TestV014FieldShorthand(t *testing.T) {
	t.Parallel()
	src := `struct Point {
	x: int
	y: int
}

struct RefPair {
	val: int
	r: mut int
}

enum Shape {
	Circle(r: int)
	Rect(w: int, h: int)
}

error Bad(code: int, msg: str)

Bump(n: mut int): int {
	*n += 10
	return *n
}

MakePoint(x: int, y: int): Point {
	return Point(x, y)
}

MakeRev(x: int, y: int): Point {
	return Point(y, x)
}

MakeMixed(x: int, y: int): Point {
	return Point(x, y: y + 1)
}

MakeShape(w: int, h: int): Shape {
	return Shape.Rect(w, h)
}

MakeErr(code: int, msg: str): Bad!int {
	fail Bad(code, msg)
}

BorrowOrder(var val: int): int {
	p := RefPair(r: mut val, val)
	*p.r += 5
	return p.val * 100 + *p.r
}

H(): int {
	a := MakePoint(2, 3)
	b := MakeRev(4, 5)
	c := MakeMixed(6, 7)
	s := MakeShape(8, 9)
	area := match s {
		.Circle(r) { r }
		.Rect(w, h) { w * h }
	}
	ec := MakeErr(11, "bad") else e { e.code }
	bo := BorrowOrder(7)
	return a.x + a.y*10 + b.x + b.y*10 + c.x + c.y*10 + area + ec + bo
}
`
	got, err := evalH(t, src)
	if err != nil {
		t.Fatalf("eval failed: %+v", err)
	}
	// a: 2 + 30 = 32
	// b: x=4, y=5 -> 4 + 50 = 54
	// c: x=6, y=8 -> 6 + 80 = 86
	// area: 8*9 = 72
	// ec: 11
	// bo: val read before mut val -> p.val=7, *p.r=12 -> 712
	want := int64(32 + 54 + 86 + 72 + 11 + 712)
	if got != want {
		t.Fatalf("H() = %d, want %d", got, want)
	}
}

func TestV014ZeroAndRestZero(t *testing.T) {
	t.Parallel()
	t.Run("runtime values and aggregates", func(t *testing.T) {
		t.Parallel()
		src := `struct Point {
	x: i32
	y: i32
}

enum OptStr {
	Some(s: str)
	None
}

struct Named {
	name: str
	count: int
	flag: bool
	opt: ?mut int
	niche: OptStr
}

enum Tagged {
	A(x: int, y: str)
	Empty
}

error PayloadErr(code: int, msg: str)

struct Pos {
	a: int
	b: int
	invariant a > 0 && b >= 0
}

Make[T: Zero](): T {
	return Zero[T]()
}

CheckGeneric(): int {
	p := Make[Point]()
	return int(p.x) + int(p.y)
}

InferredZero(c: bool): Point {
	return if c { Zero() } else { Point(x: 1, y: 2) }
}

FailErr(): PayloadErr!int {
	fail PayloadErr(msg: "oops", ..zero)
}

H(): int {
	z1: i32 = Zero()
	z2 := Zero[Point]()
	z3 := Point(..zero)
	z4 := InferredZero(true)
	n := Named(name: "hi", ..zero)
	has_opt := if n.opt.IsNone() { 1 } else { 0 }
	is_niche_none := match n.niche {
		.None { 1 }
		.Some(..) { 0 }
	}
	is_flag_false := if !n.flag { 1 } else { 0 }
	tv := Tagged.A(y: "ok", ..zero)
	tx := match tv {
		.A(x, ..) { x }
		.Empty { 99 }
	}
	ec := FailErr() else e { e.code }
	pos := Pos(a: 5, ..zero)
	return int(z1) + int(z2.x) + int(z2.y) + int(z3.x) + int(z3.y) +
		int(z4.x) + int(z4.y) + n.count + has_opt + is_niche_none +
		is_flag_false + tx + ec + pos.a + pos.b + n.name.Len()
}
`
		l := lowerSrc(t, src)
		wantIn(t, l.print("Make"), "Zero[")
		wantIn(t, l.print("H"), "Zero[")
		// CheckGeneric calls generic Make[Point] (not monomorphized in lower's
		// single-module eval), so evaluate H directly without calling Make.
		got, err := evalH(t, src)
		if err != nil {
			t.Fatalf("eval failed: %+v", err)
		}
		// hasOpt=1, isNicheNone=1, isFlagFalse=1, pos.a=5, name.Len()=2 -> 10
		if got != 10 {
			t.Fatalf("H() = %d, want 10", got)
		}
	})

	t.Run("invariant checked on ..zero struct construction", func(t *testing.T) {
		t.Parallel()
		src := `struct Pos {
	a: int
	b: int
	invariant a > 0 && b >= 0
}

H(): int {
	p := Pos(b: 1, ..zero)
	return p.a
}
`
		l := lowerSrc(t, src)
		wantIn(t, l.print("H"), "Zero[int]", "Pos#invariant")
		_, err := evalH(t, src)
		if err == nil || err.Panic != types.PanicContract {
			t.Fatalf("expected PanicContract for Pos(b: 1, ..zero), got %+v", err)
		}
	})

	t.Run("const Zero and ..zero evaluation", func(t *testing.T) {
		t.Parallel()
		src := `struct Point {
	x: i32
	y: i32
}

const C1 = Zero[Point]()
const C2: Point = Zero()
const C3 = Point(x: 7, ..zero)
`
		l := lowerSrc(t, src)
		v1 := evalConst(t, l, "C1")
		for i, b := range v1.Bytes {
			if b != 0 {
				t.Fatalf("C1 byte %d = %d, want 0", i, b)
			}
		}
		v2 := evalConst(t, l, "C2")
		for i, b := range v2.Bytes {
			if b != 0 {
				t.Fatalf("C2 byte %d = %d, want 0", i, b)
			}
		}
		v3 := evalConst(t, l, "C3")
		x := int32(binary.LittleEndian.Uint32(v3.Bytes[0:4]))
		y := int32(binary.LittleEndian.Uint32(v3.Bytes[4:8]))
		if x != 7 || y != 0 {
			t.Fatalf("C3 = (%d, %d), want (7, 0)", x, y)
		}
	})
}

func TestV014ExplicitReborrow(t *testing.T) {
	t.Parallel()
	t.Run("MIR equivalence with explicit deref and slice forms", func(t *testing.T) {
		t.Parallel()
		src := `TakeRef(x: &int): int { return *x }
TakeMut(x: mut int): int {
	*x += 1
	return *x
}
TakeSlice(xs: []u8): int { return xs.Len() }
TakeMutSlice(xs: mut []u8): int { return xs.Len() }

RefNew(w: mut int): int { return TakeRef(&w) }
RefOld(w: mut int): int { return TakeRef(&*w) }

RefRefNew(r: &int): int { return TakeRef(&r) }
RefRefOld(r: &int): int { return TakeRef(&*r) }

MutNew(w: mut int): int { return TakeMut(mut w) }
MutOld(w: mut int): int { return TakeMut(mut *w) }

SlNew(s: mut []u8): int { return TakeSlice(&s) }
SlOld(s: mut []u8): int { return TakeSlice(s[..]) }

MutSlNew(s: mut []u8): int { return TakeMutSlice(mut s) }
MutSlOld(s: mut []u8): int { return TakeMutSlice(mut *s) }

ArrMutSlNew(a: mut [3]u8): int { return TakeSlice(&a) }
ArrMutSlOld(a: mut [3]u8): int { return TakeSlice(&*a) }

ArrRefSlNew(a: &[3]u8): int { return TakeSlice(&a) }
ArrRefSlOld(a: &[3]u8): int { return TakeSlice(&*a) }

ArrMutMutSlNew(a: mut [3]u8): int { return TakeMutSlice(mut a) }
ArrMutMutSlOld(a: mut [3]u8): int { return TakeMutSlice(mut *a) }
`
		l := lowerSrc(t, src)
		stripHeader := func(s string) string {
			if i := strings.IndexByte(s, '\n'); i >= 0 {
				return s[i+1:]
			}
			return s
		}
		pairs := [][2]string{
			{"RefNew", "RefOld"},
			{"RefRefNew", "RefRefOld"},
			{"MutNew", "MutOld"},
			{"SlNew", "SlOld"},
			{"MutSlNew", "MutSlOld"},
			{"ArrMutSlNew", "ArrMutSlOld"},
			{"ArrRefSlNew", "ArrRefSlOld"},
			{"ArrMutMutSlNew", "ArrMutMutSlOld"},
		}
		for _, pair := range pairs {
			got := stripHeader(l.print(pair[0]))
			want := stripHeader(l.print(pair[1]))
			if got != want {
				t.Errorf("%s MIR differs from %s:\ngot:\n%s\nwant:\n%s", pair[0], pair[1], got, want)
			}
		}
	})

	t.Run("complex operands, closures, consts, and preserved Swap/RawOf", func(t *testing.T) {
		t.Parallel()
		src := `TakeRef(x: &int): int { return *x }
TakeMut(x: mut int): int {
	*x += 1
	return *x
}
TakeSlice(xs: []u8): int { return xs.Len() }
TakeMutSlice(xs: mut []u8): int {
	xs[0] += 1
	return int(xs[0])
}
RawOf[T](x: &T): *T {
	Panic("stub")
}

struct Holder {
	r: mut int
	s: mut []u8
}

Holder.Mut(mut self): mut int from self {
	return mut self.r
}

Holder.Run(mut self): int {
	a := TakeMut(mut self.r)
	b := TakeRef(&self.r)
	c := TakeSlice(&self.s)
	d := TakeMutSlice(mut self.s)
	e := TakeMut(mut self.Mut())
	return a + b + c + d + e
}

BranchReborrow(c: bool, a: mut int, b: mut int): int {
	x := TakeRef(&(if c { a } else { b }))
	return x
}

BranchMutReborrow(c: bool, a: mut int, b: mut int): int {
	return TakeMut(mut (if c { a } else { b }))
}

ElseReborrow(o: ?mut int): int {
	return TakeMut(mut (o else return 0))
}

KeepSwapAndRaw(var ra: mut int, var rc: mut int, st: mut int) {
	Swap(mut ra, mut rc)
	_ = RawOf(&*st)
}

Apply(const f: fn()) {
	f()
}

ClosureReborrow(r: mut int, s: mut []u8) {
	Apply(fn() {
		_ = TakeMut(mut r)
		_ = TakeMutSlice(mut s)
	})
}

const RConst: &int = &42

ConstReborrow(): int {
	return TakeRef(&RConst)
}

H(): int {
	var n := 10
	var buf: [3]u8 = [1, 2, 3]
	var h := Holder(r: mut n, s: mut buf[..])
	r1 := h.Run()
	var a := 20
	var b := 30
	r2 := BranchReborrow(true, mut a, mut b)
	r3 := BranchMutReborrow(false, mut a, mut b)
	r4 := ElseReborrow(some(mut a))
	return r1 + r2 + r3 + r4
}
`
		l := lowerSrc(t, src)
		// Swap(mut ra, mut rc) must remain mut (mut int), NOT mut *ra.
		swapMIR := l.print("KeepSwapAndRaw")
		if strings.Contains(swapMIR, "mut *_1") || strings.Contains(swapMIR, "mut *_2") {
			t.Errorf("Swap(mut ra, mut rc) was wrongly reborrowed:\n%s", swapMIR)
		}
		wantIn(t, swapMIR, "mut _1", "mut _2", "&(*_3)")
		got, err := evalH(t, src)
		if err != nil {
			t.Fatalf("eval failed: %+v", err)
		}
		// h.Run(): a=11, b=11, c=3, d=2, e=12 -> 39
		// r2=20, r3=31, r4=21 -> 39+20+31+21 = 111
		if got != 111 {
			t.Fatalf("H() = %d, want 111", got)
		}
	})
}

func TestV014PartialDestructureAndTakeWhole(t *testing.T) {
	t.Parallel()
	src := `linear view struct BufOnly {
	buf: mut []u8
}

linear view struct Mixed {
	a: int
	buf: mut []u8
}

view struct ViewOnly {
	buf: mut []u8
}

struct Inner {
	a: int
	buf: mut []u8
}

struct Outer {
	inner: Inner
	b: int
}

linear struct Lin {
	h: int
}

enum ELin {
	Full(l: Lin, n: int)
	Pair(a: int, b: Cell[int])
	Empty
}

DestructBufOnly(s: BufOnly) {
	BufOnly(..) := s
}

DestructMixed(s: Mixed): int {
	Mixed(a, ..) := s
	return a
}

DestructViewOnly(v: ViewOnly) {
	ViewOnly(..) := v
}

DestructRecPartial(r: (a: int, buf: mut []u8)): int {
	(a, ..) := r
	return a
}

DestructNested(o: Outer): int {
	Outer(inner: Inner(a, ..), ..) := o
	return a
}

MatchBufOnlyRest(s: BufOnly): int {
	return match s {
		BufOnly(..) { 1 }
	}
}

MatchBufOnlyBind(s: BufOnly): int {
	return match s {
		BufOnly(buf) { buf.Len() }
	}
}

MatchMixedRest(s: Mixed): int {
	return match s {
		Mixed(a, ..) { a }
	}
}

MatchELin(e: ELin): int {
	return match e {
		.Full(l: Lin(h), n) { h + n }
		.Pair(a, ..) { a }
		.Empty { 0 }
	}
}

MatchELinAlt(e: ELin): int {
	return match e {
		.Full(l: Lin(h), n) { h + n }
		.Pair(a: 1, ..) | .Pair(a: 2, ..) { 10 }
		.Pair(..) { 20 }
		.Empty { 0 }
	}
}

H(): int {
	var b1: [2]u8 = [1, 2]
	DestructBufOnly(BufOnly(buf: mut b1[..]))
	r1 := DestructMixed(Mixed(a: 7, buf: mut b1[..]))
	DestructViewOnly(ViewOnly(buf: mut b1[..]))
	r0 := DestructRecPartial((a: 4, buf: mut b1[..]))
	r2 := DestructNested(Outer(inner: Inner(a: 8, buf: mut b1[..]), b: 9))
	r3 := MatchBufOnlyRest(BufOnly(buf: mut b1[..]))
	r4 := MatchBufOnlyBind(BufOnly(buf: mut b1[..]))
	r5 := MatchMixedRest(Mixed(a: 13, buf: mut b1[..]))
	return r0 + r1 + r2 + r3 + r4 + r5
}
`
	l := lowerSrc(t, src)
	// BufOnly(..) must move field 0 so borrow sees the linear struct consumed.
	destrMIR := l.print("DestructBufOnly")
	wantIn(t, destrMIR, "= move "+scrutinee(t, destrMIR)+".0")
	restMIR := l.print("MatchBufOnlyRest")
	wantIn(t, restMIR, "= move "+scrutinee(t, restMIR)+".0")
	// MatchBufOnlyBind already moves buf = move <scr>.0; must not move it twice.
	bindMIR := l.print("MatchBufOnlyBind")
	if x := scrutinee(t, bindMIR); strings.Count(bindMIR, "= move "+x+".0") != 1 {
		t.Errorf("MatchBufOnlyBind moved %s.0 != 1 times:\n%s", x, bindMIR)
	}
	// MatchMixedRest should take scalar field 0 (int), not buf (field 1).
	mixedMIR := l.print("MatchMixedRest")
	if x := scrutinee(t, mixedMIR); !strings.Contains(mixedMIR, "= move "+x+".0") || strings.Contains(mixedMIR, "= move "+x+".1") {
		t.Errorf("MatchMixedRest should take scalar field 0 only:\n%s", mixedMIR)
	}
	// MatchELin on .Pair(a, ..) must emit a take on (.Pair).0 so borrow consumes ELin.
	elinMIR := l.print("MatchELin")
	if x := scrutinee(t, elinMIR); !strings.Contains(elinMIR, "= move ("+x+" as variant1).0") {
		t.Errorf("MatchELin missing take for .Pair(a, ..):\n%s", elinMIR)
	}
	got, err := evalH(t, src)
	if err != nil {
		t.Fatalf("eval failed: %+v", err)
	}
	// 4 + 7 + 8 + 1 + 2 + 13 = 35
	if got != 35 {
		t.Fatalf("H() = %d, want 35", got)
	}
}

func TestV014BindCondAndInHead(t *testing.T) {
	t.Parallel()
	src := `struct S {
	a: int
	b: int
}

linear struct LinS {
	a: int
	b: int
}

linear view struct LinBuf {
	buf: mut []u8
}

struct Counter {
	n: int
}

Counter.Next(mut self): ?LinS {
	if self.n <= 0 {
		return none
	}
	self.n -= 1
	return some(LinS(a: self.n + 1, b: 99))
}

struct BufIter {
	n: int
	buf: mut []u8
}

BufIter.Next(mut self): ?LinBuf from self {
	if self.n <= 0 {
		return none
	}
	self.n -= 1
	return some(LinBuf(buf: mut self.buf))
}

IfVar(opt: ?int): int {
	if var x := opt {
		x += 10
		return x
	}
	return 0
}

ForVar(): int {
	var c := Counter(n: 3)
	var sum := 0
	for var LinS(a, ..) := c.Next() {
		a += 1
		sum += a
	}
	return sum
}

ForBreakLin(): int {
	var c := Counter(n: 5)
	var sum := 0
	for LinS(a, ..) := c.Next() {
		if a == 3 {
			break
		}
		sum += a
	}
	return sum
}

IfLinPat(opt: ?LinS): int {
	if LinS(a, ..) := opt {
		return a
	}
	return 0
}

IfVarArr(opt: ?[2]int): int {
	if var [a, b] := opt {
		a += b
		return a
	}
	return 0
}

ForIterRest(): int {
	var sum := 0
	for LinS(..) in Counter(n: 4) {
		sum += 1
	}
	return sum
}

ForIterBufRest(buf: mut []u8): int {
	var count := 0
	for LinBuf(..) in BufIter(n: 3, buf) {
		count += 1
	}
	return count
}

ForSlicePatterns(xs: []S, arrs: [][2]int): int {
	var sum := 0
	for S(a, ..) in xs {
		sum += a
	}
	for [a, b] in arrs {
		sum += a * 10 + b
	}
	return sum
}

H(): int {
	r1 := IfVar(some(5))
	r2 := ForVar()
	r3 := ForBreakLin()
	r4 := IfLinPat(some(LinS(a: 11, b: 22)))
	r5 := IfVarArr(some([3, 4]))
	r6 := ForIterRest()
	var buf: [2]u8 = [1, 2]
	r7 := ForIterBufRest(mut buf[..])
	ss := [S(a: 1, b: 9), S(a: 2, b: 8)]
	as := [[1, 2], [3, 4]]
	r8 := ForSlicePatterns(ss[..], as[..])
	return r1 + r2 + r3 + r4 + r5 + r6 + r7 + r8
}
`
	l := lowerSrc(t, src)
	// Verify Local.Var is set for `if var x := opt` and `for var LinS(a, ..)`.
	checkHasVarLocal := func(fnName string) {
		t.Helper()
		b := l.body(fnName)
		found := false
		for _, loc := range b.Locals {
			if loc.Kind == mir.LocalUser && loc.Var {
				found = true
				break
			}
		}
		if !found {
			t.Errorf("%s has no var LocalUser:\n%s", fnName, l.print(fnName))
		}
	}
	checkHasVarLocal("IfVar")
	checkHasVarLocal("ForVar")
	checkHasVarLocal("IfVarArr")
	// ForIterRest and ForIterBufRest must emit a take for LinS(..)/LinBuf(..).
	if !strings.Contains(l.print("ForIterRest"), "= move _") {
		t.Errorf("ForIterRest missing take:\n%s", l.print("ForIterRest"))
	}
	if !strings.Contains(l.print("ForIterBufRest"), ".0") {
		t.Errorf("ForIterBufRest missing field take:\n%s", l.print("ForIterBufRest"))
	}

	got, err := evalH(t, src)
	if err != nil {
		t.Fatalf("eval failed: %+v", err)
	}
	// r1 = 15
	// r2 = (3+1)+(2+1)+(1+1) = 9
	// r3 = 5+4 = 9 (breaks on 3)
	// r4 = 11
	// r5 = 7
	// r6 = 4
	// r7 = 3
	// r8 = (1+2) + (12 + 34) = 49
	want := int64(15 + 9 + 9 + 11 + 7 + 4 + 3 + 49)
	if got != want {
		t.Fatalf("H() = %d, want %d", got, want)
	}
}

func TestV014BareElseBranches(t *testing.T) {
	t.Parallel()
	t.Run("closeBrace on bare block", func(t *testing.T) {
		t.Parallel()
		sp := source.Span{File: 1, Start: 10, End: 25}
		bare := &ast.Block{Base: ast.Base{Sp: sp}, Bare: true}
		got := closeBrace(bare)
		want := source.Span{File: 1, Start: 25, End: 25}
		if got != want {
			t.Fatalf("closeBrace(bare) = %+v, want %+v", got, want)
		}
	})

	t.Run("onerr semantics and runtime behavior", func(t *testing.T) {
		t.Parallel()
		src := `error E1(code: int)
error Wrap(code: int)

Fall(ok: bool): E1!int {
	if ok {
		return 10
	}
	fail E1(code: 7)
}

ElseReturnSkipsOnerr(log: mut int): int {
	onerr { *log += 100 }
	defer { *log += 1 }
	x := Fall(false) else return 5
	return x
}

ElseFailRunsOnerr(log: mut int): Wrap!int {
	onerr { *log += 100 }
	defer { *log += 1 }
	x := Fall(false) else e fail Wrap(code: e.code + 1)
	return x
}

ElseBreakSkipsOnerr(log: mut int): int {
	for {
		onerr { *log += 100 }
		defer { *log += 1 }
		x := Fall(false) else break
		return x
	}
	return 2
}

ElseContinueSkipsOnerr(log: mut int): int {
	var i := 0
	for i < 2 {
		i += 1
		onerr { *log += 100 }
		defer { *log += 1 }
		x := Fall(i == 2) else continue
		return x
	}
	return 0
}

OptElseBreakNoOnerr(log: mut int): int {
	for {
		onerr { *log += 100 }
		o: ?int = none
		x := o else break
		return x
	}
	return 3
}

H(): int {
	var log_ret := 0
	v_ret := ElseReturnSkipsOnerr(mut log_ret)
	var log_fail := 0
	v_fail := ElseFailRunsOnerr(mut log_fail) else e { e.code }
	var log_brk := 0
	v_brk := ElseBreakSkipsOnerr(mut log_brk)
	var log_cont := 0
	v_cont := ElseContinueSkipsOnerr(mut log_cont)
	var log_opt := 0
	v_opt := OptElseBreakNoOnerr(mut log_opt)
	// Expected:
	// log_ret=1, v_ret=5
	// log_fail=101, v_fail=8
	// log_brk=1, v_brk=2
	// log_cont=2 (1 on continue, 1 on return), v_cont=10
	// log_opt=0, v_opt=3
	return log_ret*1 + log_fail*10 + log_brk*100 + log_cont*1000 + log_opt*10000 +
		v_ret + v_fail + v_brk + v_cont + v_opt
}
`
		l := lowerSrc(t, src)
		// Check MIR: ExitElse on ElseReturnSkipsOnerr, onerr only where an error leaves:
		// no OriginOnerr blocks on else return, break or continue, or a ?T else break.
		hasOnerr := func(fn string) bool {
			for _, blk := range l.body(fn).Blocks {
				if blk.Origin == mir.OriginOnerr {
					return true
				}
			}
			return false
		}
		if hasOnerr("ElseReturnSkipsOnerr") {
			t.Errorf("ElseReturnSkipsOnerr unexpectedly runs onerr:\n%s", l.print("ElseReturnSkipsOnerr"))
		}
		if !hasOnerr("ElseFailRunsOnerr") {
			t.Errorf("ElseFailRunsOnerr missing onerr:\n%s", l.print("ElseFailRunsOnerr"))
		}
		if hasOnerr("ElseBreakSkipsOnerr") {
			t.Errorf("ElseBreakSkipsOnerr unexpectedly runs onerr:\n%s", l.print("ElseBreakSkipsOnerr"))
		}
		if hasOnerr("ElseContinueSkipsOnerr") {
			t.Errorf("ElseContinueSkipsOnerr unexpectedly runs onerr:\n%s", l.print("ElseContinueSkipsOnerr"))
		}
		if hasOnerr("OptElseBreakNoOnerr") {
			t.Errorf("OptElseBreakNoOnerr unexpectedly runs onerr:\n%s", l.print("OptElseBreakNoOnerr"))
		}
		hasElseReturn := false
		for _, blk := range l.body("ElseReturnSkipsOnerr").Blocks {
			if blk.Term.Kind == mir.TermReturn && blk.Term.Exit == mir.ExitElse {
				hasElseReturn = true
			}
		}
		if !hasElseReturn {
			t.Errorf("ElseReturnSkipsOnerr missing ExitElse return:\n%s", l.print("ElseReturnSkipsOnerr"))
		}

		got, err := evalH(t, src)
		if err != nil {
			t.Fatalf("eval failed: %+v", err)
		}
		want := int64(1*1 + 101*10 + 1*100 + 2*1000 + 0 + 5 + 8 + 2 + 10 + 3)
		if got != want {
			t.Fatalf("H() = %d, want %d", got, want)
		}
	})
}

func TestV014RvZeroPasses(t *testing.T) {
	t.Parallel()
	src := `F(arr: [4]int): int {
	i := Zero[int]()
	dead := Zero[i32]()
	_ = dead
	zs := Zero[[4]int]()
	return arr[i] + zs[i]
}
`
	w := newWorld(t, true)
	mod := w.add("m", opt{}, src)
	mod.wantClean(t)
	cfg := w.lowerCfg()
	id := mod.item("F")
	cb := w.c.Check(mod.m, id)
	b, proved := LowerProved(cfg, FromCheck(cfg, w.c, cb))
	// Range analysis should prove both bounds checks for [Zero[int]()] and
	// prove arr[i] + zs[i] cannot overflow (AddNoWrap since zs[i] is [0, 0]).
	proved.Fold(b)
	p := &mir.Printer{Types: w.tab, Items: w.items}
	printed := p.Print(b)
	if !strings.Contains(printed, "AddNoWrap(") {
		t.Errorf("range analysis did not prove AddNoWrap on arr[i] + Zero[[4]int]()[i]:\n%s", printed)
	}
	if proved.Len() < 2 {
		t.Errorf("expected at least 2 proved bounds checks for Zero[int]() index, got %d:\n%s", proved.Len(), printed)
	}
	// CleanMIR must handle RvZero cleanly and produce valid MIR.
	cleaned := CleanMIR(cfg, b)
	if cleaned == nil {
		t.Fatalf("CleanMIR returned nil")
	}
	env := &mir.Env{
		Types:  w.tab,
		Sig:    &w.items.Get(id).Decl.(*types.FuncDecl).Sig,
		Callee: cfg.callee,
		Known:  w.cfg.Known,
		Facts:  func(ty types.TypeID) (types.Facts, bool) { return w.c.Facts(ty), true },
	}
	if err := cleaned.Validate(env); err != nil {
		t.Fatalf("CleanMIR produced invalid MIR: %v", err)
	}
}

func TestV014ArrayDestructureWildcard(t *testing.T) {
	t.Parallel()
	src := `struct PlainIter { n: int }
PlainIter.Next(mut self): ?[2]int {
	if self.n <= 0 { return none }
	self.n -= 1
	return some([self.n * 10, self.n + 1])
}
struct CellIter { n: int }
CellIter.Next(mut self): ?[2]Cell[int] {
	if self.n <= 0 { return none }
	self.n -= 1
	return some([Cell[int].New(self.n), Cell[int].New(self.n + 1)])
}
PlainWild(xs: [2]int): int {
	[_, b] := xs
	[_, _] := xs
	return b
}
CellWild(xs: [2]Cell[int]): Cell[int] {
	[_, b] := xs
	return b
}
CellAllWild(xs: [2]Cell[int]) { [_, _] := xs }
IfPlainWild(opt: ?[2]int): int {
	if [_, b] := opt { return b }
	return 0
}
IfCellWild(opt: ?[2]Cell[int]): int {
	if [_, b] := opt { return b.Load() }
	return 0
}
IfCellAllWild(opt: ?[2]Cell[int]) { if [_, _] := opt {} }
ForPlainBindWild(): int {
	var it := PlainIter(n: 3)
	var sum := 0
	for [_, b] := it.Next() { sum += b }
	return sum
}
ForCellBindWild() {
	var it := CellIter(n: 2)
	for [_, b] := it.Next() { _ = b }
	var it2 := CellIter(n: 2)
	for [_, _] := it2.Next() {}
}
ForSliceWild(xs: [][2]int): int {
	var sum := 0
	for [_, b] in xs { sum += b }
	return sum
}
ForIterCellWild() {
	for [_, b] in CellIter(n: 2) { _ = b }
	for [_, _] in CellIter(n: 2) {}
}
H(): int {
	xs := [[1, 2], [3, 4], [5, 6]]
	return PlainWild([10, 7]) + IfPlainWild(some([20, 8])) + ForPlainBindWild() + ForSliceWild(xs[..])
}
`
	l := lowerSrc(t, src)
	if got := l.print("CellAllWild"); !strings.Contains(got, "= move _") || !strings.Contains(got, ".0") {
		t.Errorf("CellAllWild missing element take:\n%s", got)
	}
	if got := l.print("IfCellAllWild"); !strings.Contains(got, ".0") {
		t.Errorf("IfCellAllWild missing element take:\n%s", got)
	}
	got, err := evalH(t, src)
	if err != nil {
		t.Fatalf("eval failed: %+v", err)
	}
	if got != 33 { // 7 + 8 + (3+2+1) + (2+4+6)
		t.Fatalf("H() = %d, want 33", got)
	}
}

func TestV014ForHeaderElseJump(t *testing.T) {
	t.Parallel()
	src := `error E
linear struct Lin { id: int }
MakeLin(): Lin { return Lin(id: 1) }
Use(l: &Lin): bool { return l.id > 0 }
TakeLin(l: Lin, ok: bool): bool {
	Lin(id) := l
	return ok && id > 0
}
Fall(ok: bool): E!bool {
	if ok { return true }
	fail E
}
FallOpt(ok: bool): E!?int {
	if ok { return some(5) }
	fail E
}
BreakOuter(): int {
	var ran := 0
	for {
		for Fall(false) else break { ran += 1 }
		ran += 100
		break
	}
	return ran
}
BreakOuterBind(): int {
	var ran := 0
	for {
		for x := FallOpt(false) else break { ran += x }
		ran += 100
		break
	}
	return ran
}
ContinueOuter(): int {
	var i := 0
	var after := 0
	for i < 2 {
		i += 1
		for Fall(false) else continue { after += 1 }
		after += 100
	}
	return i*10 + after
}
InnerBodyBreak(): int {
	var outer := 0
	for outer < 2 {
		for Fall(true) else break { break }
		outer += 1
	}
	return outer
}
LinHeaderElseBreak() {
	for {
		for Use(&MakeLin()) && (Fall(false) else break) {}
		break
	}
}
LinArgHeaderElseBreak() {
	for {
		for TakeLin(MakeLin(), Fall(false) else break) {}
		break
	}
}
H(): int {
	return BreakOuter() + BreakOuterBind()*10 + ContinueOuter() + InnerBodyBreak()*1000
}
`
	l := lowerSrc(t, src)
	for _, fn := range []string{"BreakOuter", "BreakOuterBind"} {
		b := l.body(fn)
		if len(b.Loops) != 2 || b.Loops[0].Exit == b.Loops[1].Exit {
			t.Fatalf("%s: unexpected loops %+v:\n%s", fn, b.Loops, l.print(fn))
		}
		foundOuter := false
		for _, blk := range handlerJumps(b) {
			if blk.Term.Target != b.Loops[0].Exit {
				t.Errorf("%s: header else break targets bb%d, want outer exit bb%d:\n%s", fn, blk.Term.Target, b.Loops[0].Exit, l.print(fn))
			}
			foundOuter = true
		}
		if !foundOuter {
			t.Errorf("%s: no jump out of the else handler:\n%s", fn, l.print(fn))
		}
	}
	for _, fn := range []string{"LinHeaderElseBreak", "LinArgHeaderElseBreak"} {
		b := l.body(fn)
		linLoc := mir.NoLocal
		for i, loc := range b.Locals {
			if l.w.tab.TypeString(loc.Type, nil) == "Lin" {
				linLoc = mir.LocalID(i)
				break
			}
		}
		if linLoc == mir.NoLocal {
			t.Fatalf("%s: no Lin temporary found:\n%s", fn, l.print(fn))
		}
		endedOnBreak := false
		for _, blk := range handlerJumps(b) {
			for _, st := range blk.Stmts {
				if st.Kind == mir.StScopeEnd && st.Local == linLoc {
					endedOnBreak = true
				}
			}
		}
		if !endedOnBreak {
			t.Errorf("%s: Lin temp _%d missing StScopeEnd on header else break edge:\n%s", fn, linLoc, l.print(fn))
		}
	}
	got, err := evalH(t, src)
	if err != nil {
		t.Fatalf("eval failed: %+v", err)
	}
	if got != 2020 { // 0 + 0 + 20 + 2000
		t.Fatalf("H() = %d, want 2020", got)
	}
}

// handlerJumps are the blocks that jump out of an else handler of a call to
// the header or exit of a loop: those reached from an else edge by gotos.
func handlerJumps(b *mir.Body) []mir.Block {
	loop := map[mir.BlockID]bool{}
	for _, lp := range b.Loops {
		loop[lp.Header], loop[lp.Exit] = true, true
	}
	var out []mir.Block
	for _, call := range b.Blocks {
		if !call.Term.HasErr || call.Term.Err.Kind != mir.EdgeElse {
			continue
		}
		for id, n := call.Term.Err.Block, 0; n < len(b.Blocks); n++ {
			blk := b.Blocks[id]
			if blk.Term.Kind != mir.TermGoto {
				break
			}
			if loop[blk.Term.Target] {
				out = append(out, blk)
				break
			}
			id = blk.Term.Target
		}
	}
	return out
}
