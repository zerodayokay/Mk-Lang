// Why: a program that names every operand first and one that writes the
// operands inside the call must mean the same (doc/memory.md R13), and that
// is only a check if both come from one description.
//
// What: r13Make, which draws one program; r13Program and its text in each
// r13Mode; r13Header, the declarations every program shares; the callee and
// later-use text.
//
// How: a program is a body of int locals, arrays, a List, a container and
// references to them, one or two calls or constructors, and later uses of
// the references. The two forms are the functions Direct and Explicit of
// one module; Explicit differs only in its locals x1, x2, ... The modes
// after r13Explicit are wrong on purpose: they show the comparison sees a
// wrong order.

package corpus

import (
	"fmt"
	"maps"
	"slices"
	"strings"
	"unicode"
)

// r13Header declares what every program may use. Log, May and Boom write
// the effect log w; Next writes what it is given.
const r13Header = `error Bad

interface Num {
	Num(&self): int
}

impl Num for int {
	Num(&self): int {
		return *self
	}
}

struct P {
	x: int
	y: int
}

struct Outer {
	p: P
	xs: [4]int
}

struct InS {
	xs: []int
	k: int
}

struct HS {
	inn: InS
}

struct InM {
	xs: mut []int
	k: int
}

struct HM {
	inn: InM
}

struct HK {
	xs: mut []int
	k: int
}

struct Bag {
	at: [4]int
}

impl Slice[int] for Bag {
	Items(&self): []int {
		return self.at[..]
	}

	ItemsMut(mut self): mut []int {
		return mut self.at[..]
	}
}

P.Sum(&self, v: int): int {
	return self.x *% 7 +% self.y +% v
}

P.Add(mut self, v: int): int {
	self.x = self.x +% v
	return self.x
}

Low(v: int): int {
	return v & 3
}

Next(c: mut int): int {
	*c = *c +% 1
	return *c
}

Get(r: &int): int {
	return *r
}

Mix(a: int, m: mut int, b: int): int {
	*m = *m +% a *% 3 +% b
	return *m
}

Pick(a: &int, b: &int, v: int): &int from a, b {
	if v > 2 {
		return a
	}
	return b
}

At(xs: mut []int, i: int): mut int from xs {
	return mut xs[i & 1]
}

Tail(xs: mut []int, i: int): mut []int from xs {
	return mut xs[i & 1..]
}

MakeHM(xs: mut []int, k: int): HM from xs {
	return HM(inn: InM(xs, k))
}

OfHM(h: mut HM): mut HM from h {
	return h
}

Id[T](v: T): T {
	return v
}

Seen[T](x: &T) {
	_ = x
}

Twice(v: int): int {
	return v *% 2
}

Log(w: mut int, v: int): int {
	*w = *w *% 31 +% v
	return v
}

May(w: mut int, v: int): Bad!int {
	*w = *w *% 31 +% v +% 1
	if v & 7 == 5 {
		fail Bad
	}
	return v
}

Boom0(w: mut int, v: int): int {
	*w = *w *% 31 +% v
	if v & 3 == 3 {
		Panic("boom 0")
	}
	return v
}

Boom1(w: mut int, v: int): int {
	*w = *w *% 31 +% v
	if v & 3 == 2 {
		Panic("boom 1")
	}
	return v
}

Boom2(w: mut int, v: int): int {
	*w = *w *% 31 +% v
	if v & 1 == 1 {
		Panic("boom 2")
	}
	return v
}
`

// r13Decls are the plain locals in declaration order.
var r13Decls = []struct{ name, decl, fold string }{
	{"n", "var n := k +% 1", "n *% 3"},
	{"m", "var m := 2", "m *% 3"},
	{"c", "var c := 0", "c *% 3"},
	{"a", "var a := [1, 2, 3, k]", "a[0] *% 3 +% a[1] *% 5 +% a[2] *% 7 +% a[3]"},
	{"g", "var g := [[1, 2, 3], [4, 5, 6]]", "g[0][0] +% g[0][1] *% 3 +% g[1][0] *% 5 +% g[1][1] *% 7 +% g[1][2]"},
	{"p", "var p := P(x: 1, y: k)", "p.x *% 3 +% p.y"},
	{"ps", "var ps := [P(x: 1, y: 2), P(x: 3, y: 4), P(x: 5, y: 6)]", "ps[0].x +% ps[1].x *% 3 +% ps[2].x *% 5 +% ps[1].y"},
	{"o", "var o := Outer(p: P(x: 2, y: 3), xs: [1, 2, 3, 4])", "o.p.x +% o.xs[0] *% 3 +% o.xs[1] *% 5 +% o.xs[2]"},
	{"l", "var l := List[int].New(z)\n\tfor q in 0..4 {\n\t\tl.Push(q +% 1) else {}\n\t}", "l.Len() +% l[0] *% 3 +% l[1] *% 5 +% l[2]"},
	{"lp", "var lp := List[P].New(z)\n\tfor q in 0..2 {\n\t\tlp.Push(P(x: q, y: 2)) else {}\n\t}", "lp[0].x +% lp[1].x *% 3 +% lp[1].y"},
	{"u", "var u := Bag(at: [1, 2, 3, 4])", "u[0] +% u[1] *% 3 +% u[2] *% 5"},
	{"fv", "fv: fn(int): int = Twice", "fv(1)"},
}

// r13Mode is how a call's operands are printed.
type r13Mode uint8

const (
	r13Direct r13Mode = iota
	r13Explicit
	r13Reversed    // wrong: names the values right to left
	r13BorrowFirst // wrong: names the borrows with the values, left to right
	r13Modes
)

var r13ModeName = [r13Modes]string{"Direct", "Explicit", "Reversed", "BorrowFirst"}

// r13Call is one statement under test and what follows it.
type r13Call struct {
	form  string
	node  *r13Node
	pre   string    // the binding, up to the operand text
	post  string    // after it
	after []string  // statements that use the result
	wrap  [2]string // a loop or branch around the block
	inner []string  // later uses inside the block
	outer []string  // later uses after it
}

// r13Program is one description.
type r13Program struct {
	decls string // items generated for it: the callees and result types
	vars  string
	fold  string
	calls []r13Call
	class r13Set
	alias bool // some value and some borrow of one call share a root
}

func r13Make(data []byte) *r13Program {
	g := &r13Gen{data: data, used: r13Set{}, class: r13Set{}}
	if i := g.n(len(r13Themes) + 3); i > 0 && i <= len(r13Themes) {
		g.theme = &r13Themes[i-1]
	}
	setups, calls := g.n(4), 1
	if g.small = g.n(2) == 0; g.small {
		setups = setups/3 + 1
	} else {
		calls = g.n(4)/3 + 1
	}
	for ; setups > 0; setups-- {
		g.setup()
	}
	p := &r13Program{class: g.class}
	for ; calls > 0; calls-- {
		p.calls = append(p.calls, g.call(p))
	}
	var b strings.Builder
	var fold []string
	for _, d := range r13Decls {
		if g.used[d.name] {
			fmt.Fprintf(&b, "\t%s\n", d.decl)
			fold = append(fold, "\tout = out *% 31 +% ("+d.fold+")\n")
		}
	}
	// A reference no operand or later use names is left out (E0208). A
	// reference to a reference names an earlier one.
	named := map[string]bool{}
	note := func(text string) {
		for _, w := range strings.FieldsFunc(text, func(c rune) bool { return c != '_' && !unicode.IsLetter(c) && !unicode.IsDigit(c) }) {
			named[w] = true
		}
	}
	for _, c := range p.calls {
		note(c.node.text() + " " + strings.Join(c.inner, " ") + " " + strings.Join(c.outer, " "))
	}
	var refs []string
	for _, r := range slices.Backward(g.refs) {
		if named[r.name] {
			note(r.decl)
			refs = append(refs, "\t"+r.decl+"\n")
		}
	}
	slices.Reverse(refs)
	b.WriteString(strings.Join(refs, ""))
	p.vars, p.fold = b.String(), strings.Join(fold, "")
	return p
}

// declare adds a local of kind, holding a loan on roots.
func (g *r13Gen) declare(kind, prefix, value string, roots r13Set) {
	name := g.id(prefix)
	ty := kind
	if kind == "mut mut int" {
		ty = "mut (mut int)"
	}
	g.refs = append(g.refs, r13Local{name, fmt.Sprintf("var %s: %s = %s", name, ty, value), kind, roots})
	g.mark("local-" + kind)
}

func (g *r13Gen) declareHM() {
	n := g.borrow(r13MutSlice, 0, false)
	g.declare("HM", "h", "HM(inn: InM(xs: "+n.text()+", k: 1))", n.roots)
}

// setup declares a reference local that lives across the call.
func (g *r13Gen) setup() {
	add := g.declare
	k := g.n(10)
	switch k {
	case 0, 1:
		n := g.borrow(r13Mut, 0, false)
		add("mut int", "r", n.text(), n.roots)
	case 2, 3:
		n := g.borrow(r13Ref, 0, false)
		add("&int", "r", n.text(), n.roots)
	case 4:
		n := g.borrow(r13MutSlice, 0, false)
		add("mut []int", "s", n.text(), n.roots)
	case 5:
		n := g.sharedSlice()
		add("[]int", "s", n.text(), n.roots)
	case 6:
		if g.n(2) == 0 {
			g.declareHM()
		} else {
			n := g.sharedSlice()
			add("HS", "h", "HS(inn: InS(xs: "+n.text()+", k: 1))", n.roots)
		}
	case 7:
		n := g.borrow(r13MutP, 0, false)
		add("mut P", "r", n.text(), n.roots)
	case 8:
		n := g.borrow(r13RefP, 0, false)
		add("&P", "r", n.text(), n.roots)
	case 9:
		from, kind, op := "&int", "&&int", "&"
		if g.n(2) == 1 {
			from, kind, op = "mut int", "mut mut int", "mut "
		}
		r := g.ref(from)
		if r == nil {
			n := g.borrow([]r13Ty{r13Ref, r13Mut}[r13Bit(from != "&int")], 0, false)
			add(from, "r", n.text(), n.roots)
			r = &g.refs[len(g.refs)-1]
		}
		roots := maps.Clone(r.roots)
		roots[r.name] = true
		add(kind, "rr", op+r.name, roots)
	}
}

func (g *r13Gen) sharedSlice() *r13Node {
	if g.n(2) == 0 {
		return g.value(r13Slice, 0)
	}
	return g.borrow(r13Slice, 0, false)
}

func r13Bit(b bool) int {
	if b {
		return 1
	}
	return 0
}

// useOf is a later use of a reference local.
func (l r13Local) useOf() string {
	switch l.kind {
	case "&int":
		return "out = out *% 31 +% *" + l.name
	case "mut int":
		return "*" + l.name + " = *" + l.name + " +% 1"
	case "&&int":
		return "out = out *% 31 +% **" + l.name
	case "mut mut int":
		return "**" + l.name + " = **" + l.name + " +% 1"
	case "[]int":
		return "out = out *% 31 +% " + l.name + "[0]"
	case "mut []int":
		return l.name + "[0] = " + l.name + "[0] +% 1"
	case "HS":
		return "out = out *% 31 +% " + l.name + ".inn.xs[0]"
	case "HK":
		return l.name + ".xs[0] = " + l.name + ".xs[0] +% " + l.name + ".k"
	case "HM":
		return l.name + ".inn.xs[0] = " + l.name + ".inn.xs[0] +% 1"
	case "&P":
		return "out = out *% 31 +% " + l.name + ".x"
	case "mut P":
		return l.name + ".x = " + l.name + ".x +% 1"
	}
	panic("corpus: no use of " + l.kind)
}

// r13FoldOf are the statements that read x, of type ty, into acc and write
// what x may write.
func r13FoldOf(acc, x string, ty r13Ty) []string {
	mix := func(e string) string { return acc + " = " + acc + " *% 31 +% " + e }
	switch ty {
	case r13Int:
		return []string{mix(x)}
	case r13Ref:
		return []string{mix("*" + x)}
	case r13Mut:
		return []string{mix("*" + x), "*" + x + " = *" + x + " +% 1"}
	case r13Slice:
		return []string{mix(x + ".Len()"), "if " + x + ".Len() > 0 {\n\t\t" + mix(x+"[0]") + "\n\t}"}
	case r13MutSlice:
		return []string{mix(x + ".Len()"), "if " + x + ".Len() > 0 {\n\t\t" + mix(x+"[0]") + "\n\t\t" + x + "[0] = " + x + "[0] +% 5\n\t}"}
	case r13HK:
		return append(r13FoldOf(acc, x+".xs", r13MutSlice), mix(x+".k"))
	case r13HM, r13MutHM:
		return append(r13FoldOf(acc, x+".inn.xs", r13MutSlice), mix(x+".inn.k"))
	case r13P, r13RefP:
		return []string{mix(x + ".x"), mix(x + ".y")}
	case r13MutP:
		return []string{mix(x + ".x"), mix(x + ".y"), x + ".x = " + x + ".x +% 3"}
	case r13List:
		return []string{mix(x + ".Len()")}
	case r13MutList:
		return []string{mix(x + ".Len()"), x + ".Push(9) else {}"}
	case r13Fn:
		return []string{mix(x + "(2)")}
	}
	panic("corpus: no fold of " + r13TyText[ty])
}

// operand is one operand of type ty in the borrow form ty has, or a value.
// stored: it is a literal's field, so a reference local may move into it.
func (g *r13Gen) operand(inferred, stored bool) *r13Node {
	switch g.n(20) {
	default:
		return g.value(r13Int, 2)
	case 5, 6:
		return g.borrow(r13Mut, 1, inferred)
	case 7, 8:
		return g.borrow(r13Ref, 1, inferred)
	case 9:
		return g.borrow(r13MutSlice, 1, inferred)
	case 10:
		if inferred { // only an expected type converts an array
			return g.value(r13Slice, 1)
		}
		return g.borrow(r13Slice, 1, false)
	case 11:
		return g.borrow([]r13Ty{r13MutP, r13RefP}[g.n(2)], 1, inferred)
	case 12:
		return g.borrow([]r13Ty{r13MutList, r13List}[g.n(2)], 1, inferred)
	case 13:
		return g.value(r13P, 1)
	case 14:
		return g.value([]r13Ty{r13Slice, r13Ref}[g.n(2)], 1)
	case 16:
		return g.value(r13HM, 1)
	case 17:
		if g.n(2) == 0 {
			return g.borrow(r13MutHM, 1, inferred)
		}
		return g.value(r13MutHM, 1)
	case 18, 19:
		if stored {
			return g.movedRef()
		}
		return g.value(r13MutHM, 1)
	case 15:
		return g.value([]r13Ty{r13MutSlice, r13Mut}[g.n(2)], 1)
	}
}

func (g *r13Gen) call(p *r13Program) r13Call {
	c := r13Call{}
	c.form = []string{"call", "method", "list-method", "constructor", "record", "generic", "generic-explicit",
		"fn-value", "const-fn", "slice-method", "value-method", "container-method", "enum", "array", "assign", "assign"}[g.n(16)]
	g.mark("form-" + c.form)
	v := g.id("v")
	c.pre = v + " := "
	c.after = []string{"out = out *% 31 +% " + v}
	switch c.form {
	case "list-method", "slice-method":
		g.builtin(&c)
	case "assign":
		g.assign(&c)
	default:
		g.generated(p, &c, v)
	}
	if len(c.after) == 1 && strings.HasSuffix(c.pre, v+" := ") && c.after[0] == "out = out *% 31 +% "+v && g.n(4) == 3 {
		g.mark("condition")
		c.pre = strings.TrimSuffix(c.pre, v+" := ") + "if "
		c.post, c.after = " > 3 {\n\t\t\tout = out +% 1\n\t\t}", nil
	}
	switch g.n(6) {
	case 3:
		g.mark("loop")
		q := g.id("q")
		c.wrap = [2]string{"\tfor " + q + " in 0..2 {\n\t\tout = out +% " + q + "\n", "\t}\n"}
	case 4:
		g.mark("branch")
		c.wrap = [2]string{"\tif k > 0 {\n", "\t}\n"}
	case 5:
		g.mark("while")
		q := g.id("q")
		c.wrap = [2]string{"\tvar " + q + " := 0\n\tfor " + q + " < 2 {\n\t\t" + q + " += 1\n", "\t\tif out == 7 {\n\t\t\tbreak\n\t\t}\n\t}\n"}
	default:
		c.wrap = [2]string{"\tif true {\n", "\t}\n"}
	}
	for _, r := range g.refs {
		switch g.n(6) {
		case 4:
			c.inner = append(c.inner, r.useOf())
			g.mark("later-use")
		case 5:
			c.outer = append(c.outer, r.useOf())
			g.mark("later-use")
		}
	}
	borrows, values := r13Set{}, r13Set{}
	for _, k := range c.node.kids {
		if k.borrow {
			borrows.add(k.roots)
		} else {
			values.add(k.roots)
		}
	}
	p.alias = p.alias || borrows.meets(values)
	return c
}

// assign is a plain or compound assignment, whose right side is evaluated
// before its place: the explicit form names the right side alone.
func (g *r13Gen) assign(c *r13Call) {
	p := g.n(4) == 3
	lent := !p && g.n(4) == 3
	var pl r13Place
	var v *r13Node
	if lent {
		// An index that reads what the right side's reference has lent.
		g.mark("lent-index")
		r := g.lentN()
		pl = g.placeAt(g.local("a"), "a[", "]", r13Leaf(r13Int, "n", "n"), "a", true, nil)
		v = r13Leaf(r13Int, "*"+r.name, r13Keys(r)...).through()
	} else {
		pl = g.place(p, true, 1)
	}
	pl.node.borrow, pl.node.victim, pl.node.excl, pl.node.mut = true, pl.safe, true, true
	op, ty := []string{" = ", " +%= ", " *%= "}[g.n(3)], r13Int
	if p {
		op, ty = " = ", r13P
	}
	if op != " = " {
		g.mark("compound-assign")
	}
	c.pre, c.after = "", nil
	if v == nil {
		v = g.value(ty, 2)
	}
	c.node = r13Join(r13Int, true, []string{"", op, ""}, pl.node, v)
}

// builtin is a std method with an exclusive receiver.
func (g *r13Gen) builtin(c *r13Call) {
	v := func() *r13Node { return g.value(r13Int, 2) }
	recv := r13Leaf(r13MutList, g.local("l"), "l")
	recv.borrow, recv.victim, recv.excl, recv.mut = true, "l", true, true
	if c.form == "slice-method" {
		recv = g.borrow(r13MutSlice, 1, true)
		recv.seg[0] = "(" + recv.seg[0] + ")"
		if g.n(2) == 1 {
			recv = r13Leaf(r13MutSlice, g.local("a"), "a")
			recv.borrow, recv.victim, recv.excl, recv.mut = true, "a", true, true
		}
		if g.n(2) == 1 {
			c.node = r13Join(r13Int, true, []string{"", ".Swap(", ", ", ")"}, recv, v(), v())
		} else {
			c.node = r13Join(r13Int, true, []string{"", ".Fill(", ")"}, recv, v())
		}
		c.pre, c.after = "", nil
		return
	}
	c.pre, c.post, c.after = "", " else {}", nil
	switch g.n(6) {
	default:
		c.node = r13Join(r13Int, true, []string{"", ".Push(", ")"}, recv, v())
	case 3:
		c.node = r13Join(r13Int, true, []string{"", ".Insert(", ", ", ")"}, recv, v(), v())
	case 4:
		c.node = r13Join(r13Int, true, []string{"", ".Swap(", ", ", ")"}, recv, v(), v())
		c.post = ""
	case 5:
		c.node = r13Join(r13Int, true, []string{"", ".Extend(", ")"}, recv, g.value(r13Slice, 1))
	}
}

// generated is a call of a function, method or constructor declared for it.
func (g *r13Gen) generated(p *r13Program, c *r13Call, v string) {
	id := g.id("")
	generic := strings.HasPrefix(c.form, "generic")
	untyped := c.form == "record" && g.n(2) == 1
	ops := []*r13Node{}
	stored := c.form == "constructor" || c.form == "record" || c.form == "enum"
	if c.form == "array" {
		g.arrayOf(c, v)
		return
	}
	values := g.n(4) == 3 // no borrow form, so only the values' own order
	for i := g.n(3) + 2; i > 0; i-- {
		g.lend = !generic && !stored
		if values {
			ops = append(ops, g.value([]r13Ty{r13Int, r13Int, r13Int, r13P, r13HM}[g.n(5)], 1))
		} else {
			ops = append(ops, g.operand(generic || untyped, stored))
		}
		g.lend = false
	}
	switch g.n(8) {
	case 5:
		if !generic {
			ops = append(ops[:g.n(2)], g.readBeside()...)
		}
	case 6:
		if !g.mutHM {
			ops = append(ops[:g.n(2)], g.lentPair()...)
		}
	case 7:
		if stored {
			ops = append(ops[:g.n(2)], g.readThenMoved()...)
		}
	}
	if c.form == "const-fn" {
		ops = append(ops, g.literal())
	}
	if generic && !slices.ContainsFunc(ops, func(o *r13Node) bool { return o.ty == r13Int }) {
		ops = append(ops, g.value(r13Int, 2))
	}
	if stored {
		g.literalOf(p, c, v, id, ops, untyped)
		return
	}
	// The callee: folds every parameter into h, writes through each
	// exclusive one, and returns h or a reference it was given.
	var params, body, seg []string
	recv := ""
	kids := ops
	name := "F" + id
	open := name + "("
	switch c.form {
	case "method", "value-method", "container-method":
		r, ty := g.receiver(c.form)
		mode := map[r13Ty]string{r13RefP: "&self", r13MutP: "mut self", r13P: "self"}[ty]
		recv = "P."
		if c.form == "container-method" {
			recv, mode = "Bag.", r13If(ty == r13MutP, "mut self", "&self")
			body = append(body, "h = h *% 31 +% self.at[1]")
			if ty == r13MutP {
				body = append(body, "self.at[1] = self.at[1] +% 3")
			}
		} else {
			body = append(body, r13FoldOf("h", "self", ty)...)
		}
		params = append(params, mode)
		kids = append([]*r13Node{r}, ops...)
		seg, open = append(seg, ""), "."+name+"("
	}
	for i, o := range ops {
		x, ty := fmt.Sprintf("p%d", i), r13TyText[o.ty]
		switch {
		case generic && o.ty == r13Int:
			params = append(params, x+": T")
			body = append(body, "h = h *% 31 +% "+x+".Num()")
			continue
		case generic && o.ty == r13Ref:
			params = append(params, x+": &T")
			body = append(body, "h = h *% 31 +% "+x+".Num()")
			continue
		case o.ty == r13Fn:
			x = "const " + x
		}
		params = append(params, x+": "+ty)
		body = append(body, r13FoldOf("h", fmt.Sprintf("p%d", i), o.ty)...)
	}
	result, ret, flow := "int", "h", ""
	last := func(ty r13Ty) int {
		if c.form == "fn-value" || generic {
			return -1
		}
		for i := len(ops) - 1; i >= 0; i-- {
			if ops[i].ty == ty {
				return i
			}
		}
		return -1
	}
	switch g.n(5) {
	case 3:
		if i := last(r13Mut); i >= 0 {
			g.mark("result-mut")
			x := fmt.Sprintf("p%d", i)
			body = append(body, "*"+x+" = h")
			result, ret, flow = "mut int", x, " from "+x
			c.after = []string{"out = out *% 31 +% *" + v, "*" + v + " = *" + v + " +% 1"}
		}
	case 4:
		if i, j := last(r13Ref), last(r13Mut); i >= 0 && j >= 0 {
			g.mark("result-ref")
			x := fmt.Sprintf("p%d", i)
			body = append(body, fmt.Sprintf("*p%d = h", j))
			result, ret, flow = "&int", x, " from "+x
			c.after = []string{"out = out *% 31 +% *" + v}
		}
	case 2:
		if c.form != "fn-value" {
			g.mark("fallible-callee")
			body = append(body, "if h & 7 == 5 {\n\t\tfail Bad\n\t}")
			result = "Bad!int"
			c.pre += "try "
		}
	}
	gen := ""
	if generic {
		gen = "[T: Num + Plain]"
		if c.form == "generic-explicit" {
			open = name + "[int]("
		}
	}
	p.decls += "\n" + recv + name + gen + "(" + strings.Join(params, ", ") + "): " + result + flow + " {\n\tvar h := 7\n\t" +
		strings.Join(body, "\n\t") + "\n\treturn " + ret + "\n}\n"
	if c.form == "fn-value" {
		var tys []string
		for _, o := range ops {
			tys = append(tys, r13TyText[o.ty])
		}
		f := g.id("f")
		c.pre = f + ": fn(" + strings.Join(tys, ", ") + "): int = " + name + "\n\t\t" + c.pre
		open = f + "("
	}
	seg = append(seg, open)
	for range ops[1:] {
		seg = append(seg, ", ")
	}
	c.node = r13Join(r13Int, true, append(seg, ")"), kids...)
}

// receiver is the receiver of a generated method: a place it borrows, or a
// value for a `self` method. ty says which of the three modes it is.
func (g *r13Gen) receiver(form string) (*r13Node, r13Ty) {
	mut := g.n(3) > 0
	ty := r13RefP
	if mut {
		ty = r13MutP
	}
	if form == "container-method" {
		n := r13Leaf(ty, g.local("u"), "u")
		n.borrow, n.victim, n.excl, n.mut = true, "u", mut, true
		return n, ty
	}
	if form == "value-method" {
		return g.value(r13P, 0), r13P
	}
	pl := g.place(true, mut, 1)
	if !g.small && g.n(6) == 5 {
		pl = g.placeAt(g.local("ps"), "ps[", "]", g.next(), "ps", true, nil)
	}
	n := pl.node
	n.seg[0] = strings.TrimPrefix(n.seg[0], "*")
	n.ty, n.borrow, n.victim, n.excl, n.mut = ty, true, pl.safe, mut, pl.mutable
	if n.effect {
		g.mark("receiver-index-effect")
	}
	return n, ty
}

// arrayOf is an array literal of two or three values or references. R13's
// exception names arguments and constructor fields, not elements, so the
// explicit form names a borrow element in its turn, like any other.
func (g *r13Gen) arrayOf(c *r13Call, v string) {
	ty := []r13Ty{r13Int, r13Ref, r13Mut}[g.n(3)]
	var ops []*r13Node
	var seg []string
	c.after = nil
	for i := range g.n(2) + 2 {
		var o *r13Node
		switch k := g.n(3); {
		case ty == r13Int:
			o = g.value(ty, 2)
		case k == 0:
			o = g.borrow(ty, 1, false)
		case k == 1 && ty == r13Mut:
			o = g.movedRef()
		default:
			o = g.value(ty, 1)
		}
		ops = append(ops, o)
		seg = append(seg, r13If(i == 0, "[", ", "))
		c.after = append(c.after, r13FoldOf("out", fmt.Sprintf("%s[%d]", v, i), ty)...)
	}
	c.pre = fmt.Sprintf("var %s: [%d](%s) = ", v, len(ops), r13TyText[ty])
	c.node = r13Join(r13Int, true, append(seg, "]"), ops...)
	c.node.inline = true
}

// literalOf is a struct or record literal whose fields are ops, written in
// or against the declared order.
func (g *r13Gen) literalOf(p *r13Program, c *r13Call, v, id string, ops []*r13Node, untyped bool) {
	var fields, seg []string
	c.after = nil
	for i, o := range ops {
		f := fmt.Sprintf("f%d", i)
		fields = append(fields, f+": "+r13TyText[o.ty])
		seg = append(seg, r13If(i == 0, "", ", ")+f+": ")
		c.after = append(c.after, r13FoldOf("out", v+"."+f, o.ty)...)
	}
	if g.n(2) == 1 {
		g.mark("fields-reordered")
		slices.Reverse(fields)
	}
	open := "("
	if c.form == "constructor" {
		p.decls += "\nstruct S" + id + " {\n\t" + strings.Join(fields, "\n\t") + "\n}\n"
		open = "S" + id + "("
	} else if c.form == "enum" {
		p.decls += "\nenum E" + id + " {\n\tV(" + strings.Join(fields, ", ") + ")\n}\n"
		open = "E" + id + ".V("
		var names, after []string
		for i, o := range ops {
			x := g.id("y")
			names = append(names, fmt.Sprintf("f%d: %s", i, x))
			after = append(after, r13FoldOf("out", x, o.ty)...)
		}
		c.after = []string{"match " + v + " {\n\t\t.V(" + strings.Join(names, ", ") + ") {\n\t\t" + strings.Join(after, "\n\t\t") + "\n\t\t}\n\t\t}"}
	} else if !untyped {
		c.pre = v + ": (" + strings.Join(fields, ", ") + ") = "
	}
	seg[0] = open + seg[0]
	c.node = r13Join(r13Int, true, append(seg, ")"), ops...)
}

// print writes the call in mode; names holds the locals it declares.
func (c *r13Call) print(b *strings.Builder, mode r13Mode, ids *int) {
	b.WriteString(c.wrap[0])
	line := func(s string) { b.WriteString("\t\t" + s + "\n") }
	text := c.node.text()
	if mode != r13Direct {
		text = r13Named(c.node, mode, line, ids)
	}
	if c.form == "fn-value" {
		// The callee's own local is no operand: it is declared in both forms.
		decl, pre, _ := strings.Cut(c.pre, "\n\t\t")
		line(decl)
		line(pre + text + c.post)
	} else {
		line(c.pre + text + c.post)
	}
	for _, s := range slices.Concat(c.after, c.inner) {
		line(s)
	}
	b.WriteString(c.wrap[1])
	for _, s := range c.outer {
		b.WriteString("\t" + s + "\n")
	}
}

// r13Named is n's text with every operand R13 orders in a local of its own,
// nested calls included; line emits the locals.
func r13Named(n *r13Node, mode r13Mode, line func(string), ids *int) string {
	if !n.hoist {
		return n.text()
	}
	names := map[*r13Node]string{}
	kids := slices.Clone(n.kids)
	if mode == r13Reversed {
		slices.Reverse(kids)
	}
	for _, k := range kids {
		if k.borrow && !n.inline && (mode != r13BorrowFirst || k.ty == r13Fn || !r13Spelled(k)) {
			names[k] = k.text()
			continue
		}
		text := r13Named(k, mode, line, ids)
		*ids++
		names[k] = fmt.Sprintf("x%d", *ids)
		line(fmt.Sprintf("%s: %s = %s", names[k], r13TyText[k.ty], text))
	}
	return n.with(func(k *r13Node) string { return names[k] })
}

// r13Spelled reports whether k is a written borrow, not a receiver's.
func r13Spelled(k *r13Node) bool {
	return strings.HasPrefix(k.seg[0], "&") || strings.HasPrefix(k.seg[0], "mut ")
}

// function is the body named name in mode. With negative, a reference to a
// place the last call borrows is taken before that call and used after it.
func (p *r13Program) function(name string, mode r13Mode, negative *r13Negative) string {
	var b strings.Builder
	fmt.Fprintf(&b, "\n%s(k: int, w: mut int, z: &Arena): Bad!int {\n\tvar out := 0\n\t_ = z\n%s", name, p.vars)
	ids := 0
	for i := range p.calls {
		if negative != nil && negative.call == i {
			b.WriteString("\t" + negative.take + "\n")
		}
		p.calls[i].print(&b, mode, &ids)
		if negative != nil && negative.call == i {
			b.WriteString("\t" + negative.use + "\n")
		}
	}
	b.WriteString(p.fold + "\treturn out\n}\n")
	fmt.Fprintf(&b, "\nRun%s(k: int, z: &Arena): int {\n\tvar w := 7\n\tv := %s(k, mut w, z) else {\n\t\treturn w *%% 2 +%% 1\n\t}\n\treturn (w *%% 31 +%% v) *%% 2\n}\n", name, name)
	return b.String()
}

// text is the module with one function per mode.
func (p *r13Program) text(negative *r13Negative, modes ...r13Mode) string {
	b := r13Header + p.decls
	for _, m := range modes {
		b += p.function(r13ModeName[m], m, negative)
	}
	return b
}

// r13Negative is a reference that conflicts with a borrow of call: taken
// before it and used after it (R5).
type r13Negative struct {
	call      int
	take, use string
}

// negatives are the conflicting references the program has room for: a
// shared one against each exclusive borrow and an exclusive one against each
// shared borrow.
func (p *r13Program) negatives() []r13Negative {
	var out []r13Negative
	for i, c := range p.calls {
		for _, k := range c.node.kids {
			if !k.borrow || !k.excl && !k.mut {
				continue
			}
			out = append(out, r13Negative{call: i, take: "late := " + r13If(k.excl, "&", "mut ") + k.victim, use: "Seen(&late)"})
		}
	}
	return out
}
