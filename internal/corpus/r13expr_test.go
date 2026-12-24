// Why: a call may borrow a place and read it in one statement. Whether that
// is accepted, and what it computes, follows from the evaluation order of
// doc/memory.md R13, so the order needs a check that is independent of how
// calls are lowered.
//
// What: r13Gen, the byte-driven choices of one program; r13Node, an operand
// that knows whether it is an ordinary value or a borrow form; r13Place and
// the generators of places, values and borrows by type.
//
// How: every choice reads one byte, and choice 0 is the simplest one, so a
// short or zeroed input gives a small program (r13Minimise relies on it).
// Each operand is built once. r13prog_test.go prints it in place for the
// direct form and through locals for the explicit form.
//
// Three operands are left out on purpose, because naming them changes the
// program under other rules: a borrow of a temporary (R14 ends it with the
// statement, so a local holding it is E0506); a callee read from a place that
// an argument writes (tests/programs/ownelement.mk has one); and a struct that
// holds references, borrowed whole and passed on, since in a body that passes
// such a local a call may merge the loans of all its fields (remnantReach), so
// only the form with the local is E0504. A bare `mut T`
// local as an argument stays in the call, since R12 lends it there and a
// binding would move it.
// Every index that runs code stays inside its place, for the same reason
// that R13 evaluates it with the place.

package corpus

import (
	"fmt"
	"slices"
	"strings"
)

// r13Ty is an operand's type.
type r13Ty uint8

const (
	r13Int r13Ty = iota
	r13Ref
	r13Mut
	r13Slice
	r13MutSlice
	r13P
	r13RefP
	r13MutP
	r13List
	r13MutList
	r13HM
	r13MutHM
	r13HK
	r13Fn // a literal for a const parameter, formed with the borrows
	r13Tys
)

var r13TyText = [r13Tys]string{"int", "&int", "mut int", "[]int", "mut []int", "P", "&P", "mut P",
	"&List[int]", "mut List[int]", "HM", "mut HM", "HK", "fn(int): int"}

// r13Set is a set of root locals or of construct names.
type r13Set map[string]bool

func (s r13Set) add(o r13Set) {
	for k := range o {
		s[k] = true
	}
}

func (s r13Set) meets(o r13Set) bool {
	for k := range o {
		if s[k] {
			return true
		}
	}
	return false
}

// r13Node is an operand: seg and kids interleaved are its text.
type r13Node struct {
	ty     r13Ty
	borrow bool // `&p`, `mut p` or a capturing literal: formed after the values
	hoist  bool // kids are operands evaluated left to right, each nameable
	inline bool // kids are array elements: R13 forms no borrow of them late
	deref  bool // a kid or n itself reads through a reference or a view
	effect bool // evaluating it writes a local or may leave the function
	seg    []string
	kids   []*r13Node
	roots  r13Set // the locals its text reads, borrows or reaches
	// victim is a place that overlaps the one a borrow form borrows and has
	// no index that runs code; "" for a value.
	victim string
	excl   bool // the borrow is exclusive
	mut    bool // an exclusive borrow of victim is allowed
}

func r13Leaf(ty r13Ty, text string, roots ...string) *r13Node {
	n := &r13Node{ty: ty, seg: []string{text}, roots: r13Set{}}
	for _, r := range roots {
		n.roots[r] = true
	}
	return n
}

// r13Join is a node whose text is seg around kids.
func r13Join(ty r13Ty, hoist bool, seg []string, kids ...*r13Node) *r13Node {
	n := &r13Node{ty: ty, hoist: hoist, seg: seg, kids: kids, roots: r13Set{}}
	for _, k := range kids {
		n.roots.add(k.roots)
		n.effect = n.effect || k.effect
		n.deref = n.deref || k.deref
	}
	return n
}

// text prints n in place.
func (n *r13Node) text() string { return n.with(func(k *r13Node) string { return k.text() }) }

func (n *r13Node) with(kid func(*r13Node) string) string {
	var b strings.Builder
	for i, s := range n.seg {
		b.WriteString(s)
		if i < len(n.kids) {
			b.WriteString(kid(n.kids[i]))
		}
	}
	return b.String()
}

// r13Gen is one program's choices.
type r13Gen struct {
	data []byte
	at   int
	// used are the locals the program names; refs are the reference locals
	// it declares before the call, which operands may read through.
	used  r13Set
	refs  []r13Local
	class r13Set
	ids   int
	picks [2][]int // the place shapes drawn so far, int then P
	theme *r13Theme
	// small programs have one call of a few plain operands: most of what
	// two operands can do to one local shows without nesting, which more
	// often than not makes both forms illegal for some other reason.
	small bool
	// lend: the operand is an argument of a parameter with a concrete type,
	// where a bare `mut T` local is lent and formed with the borrows (R12).
	lend bool
	// mutHM: some operand is a mut HM value (holdK).
	mutHM bool
}

// r13Local is a reference local: what it reaches and how to use it later.
type r13Local struct {
	name, decl string
	kind       string // one of r13LocalKinds
	roots      r13Set
}

// n draws a choice in [0, k); 0 once the input is spent.
func (g *r13Gen) n(k int) int {
	if g.at >= len(g.data) {
		return 0
	}
	b := g.data[g.at]
	g.at++
	return int(b) % k
}

func (g *r13Gen) id(p string) string {
	g.ids++
	return fmt.Sprintf("%s%d", p, g.ids)
}

func (g *r13Gen) mark(c string) { g.class[c] = true }

// ref picks a reference local of one of kinds, or nil.
func (g *r13Gen) ref(kinds ...string) *r13Local {
	var fit []*r13Local
	for i := range g.refs {
		for _, k := range kinds {
			if g.refs[i].kind == k {
				fit = append(fit, &g.refs[i])
			}
		}
	}
	if len(fit) == 0 {
		return nil
	}
	return fit[g.n(len(fit))]
}

// r13Place is a place expression.
type r13Place struct {
	node *r13Node
	safe string // an overlapping place with no index that runs code
	// mutable: `mut` of it is allowed.
	mutable bool
}

func (g *r13Gen) local(name string) string {
	g.used[name] = true
	return name
}

// index is an index expression for a sequence of size elements. Few are out
// of range, so some calls panic with bounds.
func (g *r13Gen) index(depth, size int) *r13Node {
	if g.small {
		return r13Leaf(r13Int, fmt.Sprint(g.n(size)))
	}
	switch g.n(8) {
	default:
		return r13Leaf(r13Int, fmt.Sprint(g.n(size)))
	case 4:
		return r13Leaf(r13Int, g.local("c"), "c")
	case 5:
		return g.next()
	case 6:
		if depth <= 0 {
			return r13Leaf(r13Int, "0")
		}
		v := g.value(r13Int, depth-1)
		g.mark("index-computed")
		return r13Join(r13Int, false, []string{"Low(", ")"}, v)
	case 7:
		return r13Leaf(r13Int, fmt.Sprint(size))
	}
}

// next is an index that writes a local.
func (g *r13Gen) next() *r13Node {
	g.mark("index-effect")
	x := r13Leaf(r13Int, "Next(mut "+g.local("c")+")", "c")
	x.effect = true
	return x
}

// r13Theme keeps most places of a program in one local and what reaches it:
// a value and a borrow of one call must often meet. place holds the shapes of
// an int place and of a P place in it, -1 for none; seq is its shape in seq.
type r13Theme struct {
	place [2]int
	seq   int
}

var r13Themes = []r13Theme{{[2]int{0, -1}, -1}, {[2]int{2, -1}, 0}, {[2]int{5, -1}, 1}, {[2]int{4, -1}, 2},
	{[2]int{9, 2}, 3}, {[2]int{8, 0}, -1}, {[2]int{8, 1}, -1}, {[2]int{8, 3}, -1}, {[2]int{7, -1}, -1}}

// Kinds of reference locals a place may go through, exclusive ones first.
var (
	r13IntRefs = []string{"mut int", "mut mut int", "&int", "&&int"}
	r13SeqRefs = []string{"mut []int", "HM", "[]int", "HS"}
	r13PRefs   = []string{"mut P", "&P"}
)

// r13Kinds is kinds, or its exclusive half when mut.
func r13Kinds(kinds []string, mut bool) []string {
	if mut {
		return kinds[:len(kinds)/2]
	}
	return kinds
}

// reach is the shape of a place of type ty through a reference local there
// is, -1 when there is none.
func (g *r13Gen) reach(ty int, mut bool) int {
	var fit []int
	for _, r := range g.refs {
		switch {
		case ty == 1 && slices.Contains(r13Kinds(r13PRefs, mut), r.kind):
			fit = append(fit, 4)
		case ty == 0 && slices.Contains(r13Kinds(r13IntRefs, mut), r.kind):
			fit = append(fit, 10)
		case ty == 0 && slices.Contains(r13Kinds(r13SeqRefs, mut), r.kind):
			fit = append(fit, 13)
		case ty == 0 && r.kind == "HK":
			fit = append(fit, 16)
		case ty == 0 && slices.Contains(r13Kinds(r13PRefs, mut), r.kind):
			fit = append(fit, 8)
		}
	}
	if len(fit) == 0 {
		return -1
	}
	return fit[g.n(len(fit))]
}

// shape draws one of k place shapes: the theme's or one through a reference
// in a program with a theme, else half the time one drawn before.
func (g *r13Gen) shape(ty, k int, mut bool) int {
	if g.theme != nil && g.theme.place[ty] >= 0 {
		switch g.n(8) {
		default:
			return g.theme.place[ty]
		case 3, 4, 5, 6:
			if i := g.reach(ty, mut); i >= 0 {
				return i
			}
			return g.theme.place[ty]
		case 7:
			return g.n(k)
		}
	}
	if old := g.picks[ty]; len(old) > 0 && g.n(4) >= 2 {
		return old[g.n(len(old))]
	}
	i := g.n(k)
	g.picks[ty] = append(g.picks[ty], i)
	return i
}

func (g *r13Gen) placeAt(root, before, after string, idx *r13Node, safe string, mutable bool, roots r13Set) r13Place {
	n := r13Join(r13Int, false, []string{before, after}, idx)
	n.roots[root] = true
	n.roots.add(roots)
	return r13Place{node: n, safe: safe, mutable: mutable}
}

// place is a place of type int, or of type P when p; mutable only when mut.
func (g *r13Gen) place(p, mut bool, depth int) r13Place {
	plain := func(text, root string) r13Place {
		return r13Place{node: r13Leaf(r13Int, text, root), safe: text, mutable: true}
	}
	at := func(root, before, after string, size int, safe string) r13Place {
		g.local(root)
		return g.placeAt(root, before, after, g.index(depth, size), safe, true, nil)
	}
	if p {
		switch g.shape(1, 6, mut) {
		default:
			return plain(g.local("p"), "p")
		case 1:
			g.mark("array-struct")
			return at("ps", "ps[", "]", 3, "ps")
		case 2:
			g.mark("nested-field")
			return plain(g.local("o")+".p", "o")
		case 3:
			g.mark("list-struct")
			return at("lp", "lp[", "]", 2, "lp")
		case 4, 5:
			if r := g.ref(r13Kinds(r13PRefs, mut)...); r != nil {
				g.mark("through-ref")
				return r13Place{node: r13Leaf(r13P, "*"+r.name, r13Keys(r)...).through(), safe: "*" + r.name, mutable: r.kind == "mut P"}
			}
			return plain(g.local("p"), "p")
		}
	}
	switch g.shape(0, 17, mut) {
	default:
		return plain(g.local("n"), "n")
	case 1:
		return plain(g.local("m"), "m")
	case 2, 3:
		g.mark("array")
		return at("a", "a[", "]", 4, "a")
	case 4:
		g.mark("nested-array")
		g.local("g")
		i, j := g.index(depth, 2), g.index(depth, 3)
		n := r13Join(r13Int, false, []string{"g[", "][", "]"}, i, j)
		n.roots["g"] = true
		return r13Place{node: n, safe: "g", mutable: true}
	case 5, 6:
		g.mark("list")
		return at("l", "l[", "]", 4, "l")
	case 7:
		g.mark("container")
		return at("u", "u[", "]", 4, "u")
	case 8:
		q := g.place(true, mut, depth)
		field := []string{".x", ".y"}[g.n(2)]
		q.node.seg[len(q.node.seg)-1] += field
		if s, ok := strings.CutPrefix(q.node.seg[0], "*"); ok {
			q.node.seg[0] = s // a field reaches through the reference
		}
		q.node.ty = r13Int
		return q
	case 9:
		g.mark("nested-field")
		return at("o", "o.xs[", "]", 4, "o")
	case 10, 11, 12:
		if r := g.ref(r13Kinds(r13IntRefs, mut)...); r != nil {
			stars := "*"
			if r.kind == "mut mut int" || r.kind == "&&int" {
				stars = "**"
				g.mark("ref-to-ref")
			}
			g.mark("through-ref")
			return r13Place{node: r13Leaf(r13Int, stars+r.name, r13Keys(r)...).through(), safe: stars + r.name, mutable: strings.HasPrefix(r.kind, "mut")}
		}
		return plain(g.local("n"), "n")
	case 13, 14, 15:
		if r := g.ref(r13Kinds(r13SeqRefs, mut)...); r != nil {
			seq := r.name
			g.mark("through-slice")
			if strings.HasPrefix(r.kind, "H") {
				seq += ".inn.xs"
				g.mark("slice-in-record")
			}
			safe := seq + "[..]"
			pl := g.placeAt(r.name, seq+"[", "]", g.index(depth, 4), safe, r.kind == "mut []int" || r.kind == "HM", r.roots)
			pl.node.through()
			return pl
		}
		return at("a", "a[", "]", 4, "a")
	case 16:
		if r := g.ref("HK"); r != nil {
			return g.ownField(r)
		}
		return plain(g.local("n"), "n")
	}
}

// holdK is a local record of an exclusive slice and a number of its own. No
// program has both an HK and a call that is given a mut HM (mutHM): passed in
// a local, as the explicit form alone does, it makes the borrow checker judge
// the whole body with one loan set per local, and a borrow of h.k then keeps
// h's loan before it is formed too.
func (g *r13Gen) holdK() *r13Local {
	if r := g.ref("HK"); r != nil {
		return r
	}
	n := g.borrow(r13MutSlice, 0, false)
	g.declare("HK", "h", "HK(xs: "+n.text()+", k: 1)", n.roots)
	return &g.refs[len(g.refs)-1]
}

// ownField is the number of the holder r, beside the loan r holds.
func (g *r13Gen) ownField(r *r13Local) r13Place {
	g.mark("holder-field")
	text := r.name + ".k"
	return r13Place{node: r13Leaf(r13Int, text, r13Keys(r)...), safe: text, mutable: true}
}

// lentPair is a read of a place a holder has a loan on and a borrow of the
// holder's own number, in either order: the borrow keeps the holder's loan.
func (g *r13Gen) lentPair() []*r13Node {
	g.mark("lent-pair")
	r := g.holdK()
	read := r13Leaf(r13Int, r.name+".xs[1]", r13Keys(r)...)
	for _, p := range []struct{ root, text string }{{"a", "a[1]"}, {"l", "l[1]"}, {"g", "g[1][1]"}, {"o", "o.xs[1]"}} {
		if r.roots[p.root] {
			read = r13Leaf(r13Int, p.text, p.root)
		}
	}
	pl := g.ownField(r)
	own := pl.node
	own.borrow, own.victim, own.mut, own.excl, own.ty = true, pl.safe, true, g.n(3) > 0, r13Ref
	if own.excl {
		own.ty = r13Mut
	}
	own.seg[0] = r13If(own.excl, "mut ", "&") + own.seg[0]
	if g.n(2) == 1 {
		return []*r13Node{own, read}
	}
	return []*r13Node{read, own}
}

// readThenMoved is a read through a local and then the whole local, moved: a
// holder, or the parameter w, whose loan is the caller's.
func (g *r13Gen) readThenMoved() []*r13Node {
	g.mark("read-then-moved")
	if g.mutHM || g.n(2) == 1 {
		return []*r13Node{r13Leaf(r13Int, "*w", "w"), r13Leaf(r13Mut, "w", "w")}
	}
	r := g.holdK()
	read := r13Leaf(r13Int, r.name+[]string{".k", ".xs[1]"}[g.n(2)], r13Keys(r)...)
	return []*r13Node{read, r13Leaf(r13HK, r.name, r13Keys(r)...)}
}

// lentN is a new `mut int` local that has lent n.
func (g *r13Gen) lentN() *r13Local {
	g.declare("mut int", "r", "mut "+g.local("n"), r13Set{"n": true})
	return &g.refs[len(g.refs)-1]
}

// readBeside is a read of n, a borrow of another local and a read through a
// reference that has lent n: the first read must be done before the last one
// is given a place of its own ahead of the borrow.
func (g *r13Gen) readBeside() []*r13Node {
	g.mark("read-beside")
	r := g.lentN()
	other := r13Leaf(r13Mut, "mut "+g.local("m"), "m")
	other.borrow, other.victim, other.excl, other.mut = true, "m", true, true
	return []*r13Node{r13Leaf(r13Int, "n", "n"), other, r13Leaf(r13Int, "*"+r.name, r13Keys(r)...).through()}
}

// through marks a node that reads through a reference local.
func (n *r13Node) through() *r13Node {
	n.deref = true
	return n
}

func r13Keys(r *r13Local) []string {
	out := []string{r.name}
	for k := range r.roots {
		out = append(out, k)
	}
	return out
}

// borrow is a borrow form of type ty, one R13 forms after the values.
// inferred: no expected type directs the borrow (a generic parameter).
func (g *r13Gen) borrow(ty r13Ty, depth int, inferred bool) *r13Node {
	form := func(op string, p r13Place) *r13Node {
		n := p.node
		n.ty, n.borrow, n.victim = ty, true, p.safe
		if r, ok := strings.CutPrefix(n.seg[0], "*"); ok && g.lend && r[0] != '*' {
			g.mark("lent-ref")
			n.seg[0] = []string{"*" + r, r}[g.n(2)] // mut *r or mut r
			if op != "&" && g.n(3) == 2 {
				op = "" // r
			}
			n.seg[0] = r13If(op == "", r, n.seg[0])
		}
		n.seg[0] = op + n.seg[0]
		n.excl, n.mut = ty == r13Mut || ty == r13MutP, p.mutable
		if n.effect {
			g.mark("borrow-index-effect")
		}
		return n
	}
	seq := func() *r13Node {
		from := []string{"", "0", "1"}[g.n(3)]
		root, text, safe := "a", "a", "a"
		var roots []string
		k := g.n(6)
		if g.theme != nil && g.theme.seq >= 0 && g.n(4) < 3 {
			k = g.theme.seq
		}
		switch k {
		case 1:
			root, text, safe = "l", "l", "l"
		case 2:
			root, text, safe = "g", "g[1]", "g"
		case 3:
			root, text, safe = "o", "o.xs", "o"
		case 4, 5:
			if r := g.ref("mut []int", "HM"); r != nil {
				root, text, roots = "", r.name, r13Keys(r)
				if strings.HasPrefix(r.kind, "H") {
					text += ".inn.xs"
				}
				safe = text + "[..]"
				g.mark("through-slice")
			}
		}
		if root != "" {
			roots = []string{g.local(root)}
		}
		suffix := "[" + from + "..]"
		if !inferred && (root == "a" || root == "o") && from == "" {
			suffix = "" // a fixed array converts to a slice where one is expected
			g.mark("array-to-slice")
		}
		n := r13Leaf(ty, "mut "+text+suffix, roots...)
		n.borrow, n.victim, n.excl, n.mut = true, safe, true, true
		return n
	}
	switch ty {
	case r13Ref:
		return form("&", g.place(false, false, depth))
	case r13Mut:
		return form("mut ", g.place(false, true, depth))
	case r13RefP:
		return form("&", g.place(true, false, depth))
	case r13MutP:
		return form("mut ", g.place(true, true, depth))
	case r13Slice:
		return g.arraySlice()
	case r13MutSlice:
		return seq()
	case r13List, r13MutList:
		n := r13Leaf(ty, r13If(ty == r13List, "&", "mut ")+g.local("l"), "l")
		n.borrow, n.victim, n.excl, n.mut = true, "l", ty == r13MutList, true
		return n
	case r13MutHM:
		r := g.holder()
		n := r13Leaf(ty, "mut "+r.name, r13Keys(r)...)
		n.borrow, n.victim, n.excl, n.mut = true, r.name, true, true
		return n
	case r13Fn:
		return g.literal()
	}
	panic("corpus: no borrow form of " + r13TyText[ty])
}

// arraySlice is a shared borrow that converts to a []int where one is
// expected: of an array, or of a `mut []int`. A bare xs[a..b] is a value.
func (g *r13Gen) arraySlice() *r13Node {
	root, text, safe := "a", "a", "a"
	roots := []string{"a"}
	switch g.n(4) {
	case 1:
		root, text, safe = "o", "o.xs", "o"
	case 2:
		root, text, safe = "g", "g[1]", "g"
	case 3:
		if r := g.ref("mut []int", "HM"); r != nil {
			root, text, roots = "", r.name+r13If(r.kind == "HM", ".inn.xs", ""), r13Keys(r)
			safe = text + "[..]"
		}
	}
	if root != "" {
		roots = []string{g.local(root)}
	}
	g.mark("array-to-slice")
	n := r13Leaf(r13Slice, "&"+text, roots...)
	n.borrow, n.victim, n.mut = true, safe, true
	return n
}

func r13If(c bool, a, b string) string {
	if c {
		return a
	}
	return b
}

// literal is a fn literal that captures a local, shared or exclusively.
func (g *r13Gen) literal() *r13Node {
	x := g.id("q")
	root := []string{"n", "m", "a", "p"}[g.n(4)]
	place := g.local(root) + map[string]string{"a": "[1]", "p": ".x"}[root]
	body := "return " + x + " +% " + place
	excl := g.n(2) == 1
	if excl {
		g.mark("capture-mut")
		body = place + " = " + place + " +% " + x + "\n\t\t\treturn " + place
	} else {
		g.mark("capture")
	}
	n := r13Leaf(r13Fn, "fn("+x+": int): int {\n\t\t\t"+body+"\n\t\t}", root)
	n.borrow, n.victim, n.excl, n.mut = true, root, excl, true
	return n
}

// value is an ordinary operand of type ty.
func (g *r13Gen) value(ty r13Ty, depth int) *r13Node {
	if g.small {
		depth = 0
	}
	call := func(open string, kids ...*r13Node) *r13Node {
		seg := []string{open}
		for i := 1; i < len(kids); i++ {
			seg = append(seg, ", ")
		}
		return r13Join(ty, true, append(seg, ")"), kids...)
	}
	switch ty {
	case r13Int:
		return g.intValue(depth, call)
	case r13P:
		if depth > 0 && g.n(3) == 2 {
			g.mark("nested-constructor")
			if g.n(2) == 1 {
				return r13Join(ty, true, []string{"P(y: ", ", x: ", ")"}, g.value(r13Int, depth-1), g.value(r13Int, depth-1))
			}
			return r13Join(ty, true, []string{"P(x: ", ", y: ", ")"}, g.value(r13Int, depth-1), g.value(r13Int, depth-1))
		}
		n := g.place(true, false, depth).node
		n.ty = ty
		if strings.HasPrefix(n.seg[0], "*") {
			n.seg[0] = "(" + n.seg[0] + ")"
		}
		return n
	case r13Ref:
		if r := g.ref("&int"); r != nil && g.n(2) == 0 {
			g.mark("ref-value")
			return r13Leaf(ty, r.name, r13Keys(r)...)
		}
		g.mark("ref-result")
		return call("Pick(", g.borrow(r13Ref, 0, false), g.borrow(r13Ref, 0, false), g.value(r13Int, 0))
	case r13Mut:
		g.mark("mut-result")
		return call("At(", g.borrow(r13MutSlice, 0, false), g.value(r13Int, 0))
	case r13Slice:
		if r := g.ref("[]int", "HS"); r != nil && g.n(2) == 0 {
			g.mark("slice-value")
			return r13Leaf(ty, r.name+r13If(r.kind == "HS", ".inn.xs", ""), r13Keys(r)...)
		}
		g.mark("slice-value")
		root := []string{"a", "l"}[g.n(2)]
		return r13Leaf(ty, g.local(root)+"["+[]string{"", "1", "2"}[g.n(3)]+"..]", root)
	case r13HM:
		if g.n(4) == 3 {
			g.mark("holder-result")
			return call("MakeHM(", g.borrow(r13MutSlice, 0, false), g.value(r13Int, 0))
		}
		g.mark("moved-holder")
		r := g.holder()
		return r13Leaf(ty, r.name, r13Keys(r)...)
	case r13MutHM:
		if g.ref("HK") != nil {
			return g.value(r13Int, depth)
		}
		g.mutHM = true
		g.mark("mut-result")
		return call("OfHM(", g.borrow(r13MutHM, 0, false))
	case r13MutSlice:
		g.mark("mut-result")
		return call("Tail(", g.borrow(r13MutSlice, 0, false), g.value(r13Int, 0))
	}
	panic("corpus: no value of " + r13TyText[ty])
}

// holder is a local record of an exclusive slice, declared when there is none.
func (g *r13Gen) holder() *r13Local {
	if r := g.ref("HM"); r != nil {
		return r
	}
	g.declareHM()
	return &g.refs[len(g.refs)-1]
}

// movedRef is a `mut int` local as a value, which moves it where a binding
// would: in a literal's field.
func (g *r13Gen) movedRef() *r13Node {
	g.mark("moved-ref")
	r := g.ref("mut int")
	if r == nil {
		n := g.borrow(r13Mut, 0, false)
		g.declare("mut int", "r", n.text(), n.roots)
		r = &g.refs[len(g.refs)-1]
	}
	return r13Leaf(r13Mut, r.name, r13Keys(r)...)
}

func (g *r13Gen) intValue(depth int, call func(string, ...*r13Node) *r13Node) *r13Node {
	effect := func(n *r13Node, c string) *r13Node {
		g.mark(c)
		n.effect = true
		return n
	}
	k := g.n(28)
	if depth <= 0 && k >= 12 && k < 24 {
		k -= 12
	} else if depth <= 0 {
		k %= 24 // a read, as 24 and on are at a greater depth
	}
	switch k {
	default: // 0 to 6 and 26 on: a read of a place
		n := g.place(false, false, depth).node
		n.ty = r13Int
		return n
	case 7:
		return r13Leaf(r13Int, fmt.Sprint(g.n(10)))
	case 8:
		g.mark("method-read")
		return r13Leaf(r13Int, g.local("l")+".Len()", "l")
	case 9:
		return effect(call("Next(", g.borrow(r13Mut, 0, false)), "effect")
	case 10:
		g.mark("nested-read")
		return call("Get(", g.borrow(r13Ref, 0, false))
	case 11:
		return effect(r13Join(r13Int, true, []string{"Log(mut *w, ", ")"}, g.value(r13Int, 0)), "effect")
	case 12, 13, 24, 25:
		return effect(r13Join(r13Int, true, []string{"(try May(mut *w, ", "))"}, g.value(r13Int, depth-1)), "try")
	case 14:
		return effect(r13Join(r13Int, true, []string{"(May(mut *w, ", ") else { 3 })"}, g.value(r13Int, depth-1)), "else")
	case 15:
		return effect(r13Join(r13Int, true, []string{"Boom" + fmt.Sprint(g.n(3)) + "(mut *w, ", ")"}, g.value(r13Int, depth-1)), "panic-operand")
	case 16:
		g.mark("generic-operand")
		return call([]string{"Id(", "Id[int]("}[g.n(2)], g.value(r13Int, depth-1))
	case 17:
		g.mark("fn-value-operand")
		return call(g.local("fv")+"(", g.value(r13Int, depth-1))
	case 18, 19:
		g.mark("binary")
		// The divisor is a call, since a division of literals by zero is
		// E0303 and one that runs is a panic.
		op, end := []string{" +% ", " *% ", " / Low("}[g.n(3)], ")"
		if op == " / Low(" {
			end = "))"
		}
		n := r13Join(r13Int, true, []string{"(", op, end}, g.value(r13Int, depth-1), g.value(r13Int, depth-1))
		n.effect = n.effect || end == "))"
		return n
	case 20:
		g.mark("if-operand")
		return r13Join(r13Int, false, []string{"(if ", " > 1 { ", " } else { ", " })"},
			g.value(r13Int, 0), g.value(r13Int, depth-1), g.value(r13Int, depth-1))
	case 21:
		return effect(call("Mix(", g.value(r13Int, depth-1), g.borrow(r13Mut, 0, false), g.value(r13Int, depth-1)), "nested-call")
	case 22, 23:
		recv := g.place(true, k == 23, 0)
		if s, ok := strings.CutPrefix(recv.node.seg[0], "*"); ok {
			recv.node.seg[0] = s
		}
		recv.node.borrow = true // the automatic borrow of the receiver
		n := r13Join(r13Int, true, []string{"", r13If(k == 23, ".Add(", ".Sum("), ")"}, recv.node, g.value(r13Int, depth-1))
		if k == 23 {
			return effect(n, "method-operand")
		}
		g.mark("method-operand")
		return n
	}
}
