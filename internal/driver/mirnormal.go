// Why: `xs[int(i)]` and `xs[i]` are one program, but the first holds the
// widened index in a temporary that the second does not have, and `_ = p`
// copies p into a temporary nobody reads. To say of two bodies that they do
// the same, those temporaries have to be out of the way, and nothing else.
//
// What: normalBody, the middle form of a body as text without the temporaries
// that only carry a value from one place to the next.
//
// How: over mir.Printer's text of the body, one line per statement.
//   - A temporary is carried when its one assignment is a copy or move of a
//     place, a constant, a lossless or truncating cast of one of these, or a
//     borrow `&(*r)`, `mut (*r)` of what a local reference points to. Its uses
//     are replaced by that value when nothing the value reads can have changed
//     in between (a forward must-analysis over the blocks, in which any store
//     or call may change what a place holds), and its assignment is then left
//     out, as is one with no use at all.
//   - `mut (*r)` passed to a call is `reborrow copy r`, and `&(*r)` is
//     `copy r`: the same address, and the same loan.
//   - A lossless integer cast in an index or a slice bound goes, and so does
//     one under the cast to uint of a bounds check: the value is the same.
//     A temporary that stays and is read in such places only is an index,
//     whatever integer type it has.
//   - Scope ends of temporaries go, since those of the carried ones would
//     differ: they end a stack slot's lifetime and its debug entry, and the
//     borrow checker has refused any read after one. Locals are numbered by
//     where they first appear.
//   - The record of an expanded format has no field names (mirrecord.go).
// Everything else stays, so a check that is missing, a call that moved or a
// value read later than before still shows.

package driver

import (
	"slices"
	"strconv"
	"strings"

	"mk/internal/mir"
	"mk/internal/types"
)

// carried is a temporary's value while normalBody replaces it.
type carried struct {
	text   string // the value as an operand
	alias  mir.LocalID
	leaves []mir.LocalID // the locals the value reads
	memory bool          // it reads a part of something, which a store may change
	block  int
	line   int
}

// normalBody is b as text in the normal form above.
// formats says which functions of Print's shape only format their record
// (onlyFormats); in a call to another the names of the fields count.
func normalBody(p *mir.Printer, b *mir.Body, formats func(types.ItemID) bool) string {
	raw := withoutSites(p.Print(b))
	n, ok := newBodyLines(raw, b)
	if !ok {
		return raw // a line that does not stand for one statement: compare as printed
	}
	n.p, n.formats = p, formats
	n.formatRecords()
	n.formatTables()
	cand := n.carriers()
	for {
		vals := n.expand(cand)
		bad := n.stale(vals)
		if len(bad) == 0 {
			return n.write(vals)
		}
		for l := range bad {
			delete(cand, l)
		}
	}
}

// bodyLines is a printed body, its statements and terminators by block.
type bodyLines struct {
	p       *mir.Printer
	formats func(types.ItemID) bool
	b       *mir.Body
	head    string
	lets    []string
	blocks  [][]string // the statements, then the terminator
	labels  []string
	excl    []bool // locals ever borrowed as mut
}

func newBodyLines(raw string, b *mir.Body) (*bodyLines, bool) {
	lines := strings.Split(strings.TrimSuffix(raw, "\n"), "\n")
	want := 2 + len(b.Locals)
	for i := range b.Blocks {
		want += 2 + len(b.Blocks[i].Stmts)
	}
	if len(lines) != want {
		return nil, false
	}
	n := &bodyLines{b: b, head: lines[0], lets: lines[1 : 1+len(b.Locals)], excl: make([]bool, len(b.Locals))}
	at := 1 + len(b.Locals)
	for i := range b.Blocks {
		k := len(b.Blocks[i].Stmts) + 1
		n.labels = append(n.labels, lines[at])
		n.blocks = append(n.blocks, lines[at+1:at+1+k])
		at += 1 + k
		for s := range b.Blocks[i].Stmts {
			rv := &b.Blocks[i].Stmts[s].Rvalue
			if b.Blocks[i].Stmts[s].Kind == mir.StAssign && (rv.Kind == mir.RvRef || rv.Kind == mir.RvSlice) && rv.Borrow == mir.Exclusive && !n.derefs(rv.Place) {
				n.excl[rv.Place.Local] = true
			}
		}
	}
	return n, true
}

// derefs reports whether pl goes through a reference, so that it is no part
// of its local.
func (n *bodyLines) derefs(pl mir.Place) bool {
	for _, pr := range n.b.Proj(pl) {
		if pr.Kind == mir.ProjDeref {
			return true
		}
	}
	return false
}

// carriers are the temporaries with one assignment, of a value that can be
// written where they are read.
func (n *bodyLines) carriers() map[mir.LocalID]*carried {
	writes := make([]int, len(n.b.Locals))
	out := map[mir.LocalID]*carried{}
	for i := range n.b.Blocks {
		bl := &n.b.Blocks[i]
		for s := range bl.Stmts {
			st := &bl.Stmts[s]
			switch st.Kind {
			case mir.StAssign:
				writes[st.Place.Local]++
				_, text, isDef := strings.Cut(n.blocks[i][s], " = ")
				if !isDef || !n.setsTemp(st) { // no def: formatRecords took it out
					continue
				}
				c, ok := n.value(&st.Rvalue, text)
				if strings.HasPrefix(text, "&_") && strings.HasSuffix(text, "}") { // a field formatRecords named
					c, ok = &carried{alias: mir.NoLocal, text: text, leaves: localsIn(text)}, true
				}
				if ok {
					c.block, c.line = i, s
					out[st.Place.Local] = c
				}
			case mir.StScopeEnd, mir.StNop:
			default:
				for _, l := range localsIn(n.blocks[i][s]) {
					writes[l] += 2
				}
			}
		}
		t := &bl.Term
		if t.Kind == mir.TermCall {
			writes[t.Dest.Local]++
			if c, ok := n.pointer(t, n.blocks[i][len(bl.Stmts)]); ok {
				c.block, c.line = i, len(bl.Stmts)
				out[t.Dest.Local] = c
			}
			if t.HasErr {
				writes[t.Err.Error]++
			}
			if t.Spawn != mir.NoLocal {
				writes[t.Spawn] += 2
			}
		}
	}
	for l := range out {
		if writes[l] != 1 {
			delete(out, l)
		}
	}
	return out
}

// value is the carried form of an assigned value, text as printed.
func (n *bodyLines) value(rv *mir.Rvalue, text string) (*carried, bool) {
	c := &carried{alias: mir.NoLocal, text: text}
	operand := func(o mir.Operand) bool {
		switch o.Kind {
		case mir.OpCopy, mir.OpMove:
			c.leaves = localsIn(text)
			c.memory = o.Place.Proj.Len != 0
			return o.Kind == mir.OpCopy || !c.memory
		}
		return true
	}
	switch rv.Kind {
	case mir.RvAggregate: // one line of a format's table: an address and a function
		c.leaves = localsIn(text)
		return c, n.isCore(rv, "FmtArg")
	case mir.RvUse:
		if !operand(rv.A) {
			return nil, false
		}
		if len(c.leaves) == 1 && !c.memory {
			c.alias = c.leaves[0]
		}
		return c, true
	case mir.RvCast:
		if rv.Cast != mir.CastLossless && rv.Cast != mir.CastTrunc || !operand(rv.A) {
			return nil, false
		}
		at := n.b.OperandType(rv.A)
		if !n.p.Types.Get(at).IsInteger() || !n.p.Types.Get(rv.Type).IsInteger() {
			return nil, false
		}
		if at == rv.Type { // int(x) of an int
			c.text = text[strings.IndexByte(text, '(')+1 : len(text)-1]
		}
		return c, true
	case mir.RvRef:
		pr := n.b.Proj(rv.Place)
		if rv.Origin != mir.OriginPlain || len(pr) != 1 || pr[0].Kind != mir.ProjDeref {
			return nil, false
		}
		want, pass := types.KRef, "copy _"
		if rv.Borrow == mir.Exclusive {
			want, pass = types.KMut, "reborrow copy _"
		}
		if n.p.Types.Get(n.b.Locals[rv.Place.Local].Type).Kind != want {
			return nil, false // a raw pointer, or & of a mut reference
		}
		c.leaves = []mir.LocalID{rv.Place.Local}
		c.alias = rv.Place.Local
		c.text = pass + strconv.Itoa(int(rv.Place.Local))
		return c, true
	}
	return nil, false
}

// expand writes every value in terms of locals that stay.
func (n *bodyLines) expand(cand map[mir.LocalID]*carried) map[mir.LocalID]*carried {
	out := map[mir.LocalID]*carried{}
	var one func(l mir.LocalID) *carried
	one = func(l mir.LocalID) *carried {
		if v, ok := out[l]; ok {
			return v
		}
		c, ok := cand[l]
		if !ok {
			return nil
		}
		out[l] = nil // a value that reads itself, in a loop, stays as it is
		v := *c
		v.leaves = nil
		in := map[mir.LocalID]*carried{}
		for _, x := range c.leaves {
			if e := one(x); e != nil {
				in[x] = e
				v.leaves = append(v.leaves, e.leaves...)
				v.memory = v.memory || e.memory
			} else {
				v.leaves = append(v.leaves, x)
			}
		}
		v.text = putValues(c.text, in)
		if e := in[c.alias]; c.alias != mir.NoLocal && e != nil {
			v.alias = e.alias
		}
		out[l] = &v
		return &v
	}
	for l := range cand {
		one(l)
	}
	for l, v := range out {
		if v == nil {
			delete(out, l)
		}
	}
	return out
}

// stale are the carried temporaries with a use where their value may read a
// local that has changed since, or where it cannot be written.
func (n *bodyLines) stale(vals map[mir.LocalID]*carried) map[mir.LocalID]bool {
	bad := map[mir.LocalID]bool{}
	if len(vals) == 0 {
		return bad
	}
	idx := map[mir.LocalID]int{}
	order := make([]mir.LocalID, 0, len(vals))
	for l := range vals {
		order = append(order, l)
	}
	slices.Sort(order)
	reads := map[mir.LocalID][]int{} // local to the values that read it
	for i, l := range order {
		idx[l] = i
		for _, x := range vals[l].leaves {
			reads[x] = append(reads[x], i)
		}
	}
	words := (len(order) + 63) / 64
	var shared []int // values a call or a store through a reference may change
	var memory []int // values that any store may change
	for i, l := range order {
		if vals[l].memory {
			memory, shared = append(memory, i), append(shared, i)
		}
	}
	for x, is := range reads {
		if n.excl[x] {
			shared = append(shared, is...)
		}
	}
	type set []uint64
	clear := func(s set, is []int) {
		for _, i := range is {
			s[i/64] &^= 1 << (i % 64)
		}
	}
	// walk runs a block over the values in s that still hold; use sees each
	// line before its effect.
	walk := func(b int, s set, use func(line string, s set)) {
		bl := &n.b.Blocks[b]
		for k := range bl.Stmts {
			st := &bl.Stmts[k]
			if use != nil && st.Kind != mir.StScopeEnd {
				use(n.blocks[b][k], s)
			}
			switch st.Kind {
			case mir.StAssign:
				clear(s, reads[st.Place.Local])
				if st.Place.Proj.Len != 0 || n.b.Locals[st.Place.Local].Kind != mir.LocalTemp {
					clear(s, memory)
				}
				if n.derefs(st.Place) {
					clear(s, shared)
				}
				if i, ok := idx[st.Place.Local]; ok {
					s[i/64] |= 1 << (i % 64)
				}
			case mir.StScopeEnd, mir.StNop:
			default:
				for _, l := range localsIn(n.blocks[b][k]) {
					clear(s, reads[l])
				}
				clear(s, shared)
			}
		}
		t := &bl.Term
		if use != nil {
			use(n.blocks[b][len(bl.Stmts)], s)
		}
		if t.Kind == mir.TermCall {
			clear(s, shared)
			clear(s, reads[t.Dest.Local])
			if t.HasErr {
				clear(s, reads[t.Err.Error])
			}
			if i, ok := idx[t.Dest.Local]; ok {
				s[i/64] |= 1 << (i % 64)
			}
		}
	}
	in := make([]set, len(n.b.Blocks))
	in[mir.EntryBlock] = make(set, words)
	work := []int{int(mir.EntryBlock)}
	for len(work) > 0 {
		b := work[len(work)-1]
		work = work[:len(work)-1]
		s := slices.Clone(in[b])
		walk(b, s, nil)
		for _, to := range blocksIn(n.blocks[b][len(n.blocks[b])-1]) {
			if to >= len(in) {
				continue
			}
			if in[to] == nil {
				in[to] = slices.Clone(s)
				work = append(work, to)
				continue
			}
			changed := false
			for w := range s {
				if v := in[to][w] & s[w]; v != in[to][w] {
					in[to][w], changed = v, true
				}
			}
			if changed {
				work = append(work, to)
			}
		}
	}
	for b := range in {
		if in[b] == nil {
			continue // not reached
		}
		walk(b, slices.Clone(in[b]), func(line string, s set) {
			eachLocal(line, func(l mir.LocalID, start, end int) {
				i, ok := idx[l]
				if !ok || isDef(line, start, end) {
					return
				}
				if s[i/64]&(1<<(i%64)) == 0 {
					bad[l] = true
				}
				if _, ok := useOf(line, start, end); !ok && vals[l].alias == mir.NoLocal {
					bad[l] = true
				}
			})
		})
	}
	return bad
}

// localUse is how a use of a local stands in a line: as an index, or as a
// whole operand from the given offset.
type localUse struct {
	index bool
	from  int
}

// useOf reads the use of the local at line[start:end]; false when the local is
// the base of a longer place, or is borrowed, so only an alias can replace it.
func useOf(line string, start, end int) (localUse, bool) {
	if start > 0 && line[start-1] == '[' && end < len(line) && line[end] == ']' {
		return localUse{index: true, from: start}, true
	}
	if end < len(line) && (line[end] == '.' && !strings.HasPrefix(line[end:], "..") || line[end] == '[') {
		return localUse{}, false
	}
	for _, w := range []string{"reborrow copy ", "copy ", "move "} {
		if strings.HasSuffix(line[:start], w) {
			return localUse{from: start - len(w)}, true
		}
	}
	return localUse{}, false
}

// isDef reports whether the local at line[start:end] is what the line assigns.
func isDef(line string, start, end int) bool {
	return start == 4 && strings.HasPrefix(line[end:], " = ")
}

// eachLocal calls f with every local a line names, outside its strings.
func eachLocal(line string, f func(l mir.LocalID, start, end int)) {
	for i := 0; i < len(line); i++ {
		switch c := line[i]; {
		case c == '"' || c == '\'':
			for i++; i < len(line) && line[i] != c; i++ {
				if line[i] == '\\' {
					i++
				}
			}
		case c == '_' && (i == 0 || !isIdentChar(line[i-1])):
			j := i + 1
			for j < len(line) && line[j] >= '0' && line[j] <= '9' {
				j++
			}
			if j > i+1 && (j == len(line) || !isIdentChar(line[j])) {
				if v, err := strconv.ParseUint(line[i+1:j], 10, 32); err == nil {
					f(mir.LocalID(v), i, j)
				}
			}
			i = j - 1
		case isIdentChar(c):
			for i+1 < len(line) && isIdentChar(line[i+1]) {
				i++
			}
		}
	}
}

func localsIn(line string) []mir.LocalID {
	var out []mir.LocalID
	eachLocal(line, func(l mir.LocalID, _, _ int) { out = append(out, l) })
	return out
}

// blocksIn are the blocks a printed terminator can go to.
func blocksIn(line string) []int {
	var out []int
	for i := 0; i < len(line); i++ {
		switch c := line[i]; {
		case c == '"' || c == '\'':
			for i++; i < len(line) && line[i] != c; i++ {
				if line[i] == '\\' {
					i++
				}
			}
		case isIdentChar(c):
			j := i
			for j < len(line) && isIdentChar(line[j]) {
				j++
			}
			if strings.HasPrefix(line[i:j], "bb") {
				if v, err := strconv.Atoi(line[i+2 : j]); err == nil {
					out = append(out, v)
				}
			}
			i = j - 1
		}
	}
	return out
}

// write prints the body with the values in place and the locals numbered anew.
func (n *bodyLines) write(vals map[mir.LocalID]*carried) string {
	put := make([][]string, len(n.blocks))
	for b := range n.blocks {
		put[b] = make([]string, len(n.blocks[b]))
		for k, line := range n.blocks[b] {
			put[b][k] = putValues(line, vals)
		}
	}
	index := n.indexes(put, vals)
	var body strings.Builder
	num := map[mir.LocalID]int{}
	var order []mir.LocalID
	name := func(l mir.LocalID) string {
		if _, ok := num[l]; !ok {
			num[l] = len(order)
			order = append(order, l)
		}
		return "_" + strconv.Itoa(num[l])
	}
	for i := 0; i < len(n.b.Locals); i++ {
		if k := n.b.Locals[i].Kind; k == mir.LocalReturn || k == mir.LocalParam {
			name(mir.LocalID(i))
		}
	}
	for b := range n.blocks {
		body.WriteString(n.labels[b] + "\n")
		for k, line := range put[b] {
			if k < len(n.b.Blocks[b].Stmts) {
				switch st := &n.b.Blocks[b].Stmts[k]; st.Kind {
				case mir.StScopeEnd:
					if n.b.Locals[st.Local].Kind == mir.LocalTemp {
						continue
					}
				case mir.StAssign:
					if v := vals[st.Place.Local]; v != nil && v.block == b && v.line == k {
						continue
					}
					if index[st.Place.Local] {
						if at := strings.Index(line, " = Lossless[int]("); at >= 0 {
							line = line[:at] + " = " + line[at+len(" = Lossless[int]("):len(line)-1]
						}
					}
				}
			} else if t := &n.b.Blocks[b].Term; t.Kind == mir.TermCall {
				if v := vals[t.Dest.Local]; v != nil && v.block == b && v.line == k {
					line = "    goto bb" + strconv.Itoa(int(t.Target))
				}
			}
			body.WriteString(sortRecord(renumber(line, name)) + "\n")
		}
	}
	var out strings.Builder
	out.WriteString(n.head + "\n")
	for _, l := range order {
		if index[l] {
			out.WriteString("  let _" + strconv.Itoa(num[l]) + ": index // temp\n")
			continue
		}
		let := n.lets[l]
		out.WriteString("  let _" + strconv.Itoa(num[l]) + let[strings.IndexByte(let, ':'):] + "\n")
	}
	return out.String() + body.String() + "}\n"
}

// putValues writes the values in for their temporaries in one line.
func putValues(line string, vals map[mir.LocalID]*carried) string {
	var out strings.Builder
	at := 0
	eachLocal(line, func(l mir.LocalID, start, end int) {
		v := vals[l]
		if v == nil {
			return
		}
		u, whole := useOf(line, start, end)
		switch {
		case whole && u.index:
			out.WriteString(line[at:start] + indexValue(v.text))
		case whole:
			text := v.text
			if strings.HasPrefix(line[u.from:start], "reborrow ") {
				text = "reborrow " + strings.TrimPrefix(text, "reborrow ")
			}
			if pre := line[:u.from]; strings.HasSuffix(pre, "..") || strings.HasSuffix(pre, "[") {
				text = boundValue(text)
			}
			out.WriteString(line[at:u.from] + text)
		default:
			out.WriteString(line[at:start] + "_" + strconv.Itoa(int(v.alias)))
		}
		at = end
	})
	return widenAll(out.String() + line[at:])
}

// indexes are the temporaries that stay and are read as an index only: in an
// index step, a slice bound or a widening to uint. Whether one holds an i32 or
// that i32 as an int is the same there.
func (n *bodyLines) indexes(lines [][]string, vals map[mir.LocalID]*carried) map[mir.LocalID]bool {
	out := map[mir.LocalID]bool{}
	for l := range n.b.Locals {
		if n.b.Locals[l].Kind == mir.LocalTemp && vals[mir.LocalID(l)] == nil && n.p.Types.Get(n.b.Locals[l].Type).IsInteger() {
			out[mir.LocalID(l)] = true
		}
	}
	for b := range lines {
		for k, line := range lines[b] {
			if k < len(n.b.Blocks[b].Stmts) {
				st := &n.b.Blocks[b].Stmts[k]
				if v := vals[st.Place.Local]; st.Kind == mir.StScopeEnd || st.Kind == mir.StAssign && v != nil && v.block == b && v.line == k {
					continue // not printed
				}
			}
			eachLocal(line, func(l mir.LocalID, start, end int) {
				if !out[l] || isDef(line, start, end) && k < len(n.b.Blocks[b].Stmts) {
					return
				}
				u, whole := useOf(line, start, end)
				if whole && (u.index || strings.HasSuffix(line[:u.from], "Widen[uint](") ||
					strings.HasSuffix(line[:u.from], "..") || strings.HasSuffix(line[:u.from], "[") && strings.HasPrefix(line[end:], "..")) {
					return
				}
				delete(out, l)
			})
		}
	}
	return out
}

// widenAll spells every cast to uint in a line alike, one through int too: no
// integer type is wider than uint, so all of them give the same bits.
func widenAll(s string) string {
	const both = "Trunc[uint](Lossless[int]("
	for {
		i := strings.Index(s, both)
		if i < 0 {
			break
		}
		// The inner cast's operand ends at its closing parenthesis.
		j, depth := i+len(both), 1
		for ; j < len(s) && depth > 0; j++ {
			switch s[j] {
			case '(':
				depth++
			case ')':
				depth--
			}
		}
		s = s[:i] + "Widen[uint](" + s[i+len(both):j-1] + s[j:]
	}
	s = strings.ReplaceAll(s, "Lossless[uint](", "Widen[uint](")
	return strings.ReplaceAll(s, "Trunc[uint](", "Widen[uint](")
}

// boundValue is a slice bound without the lossless cast to int.
func boundValue(s string) string {
	if rest, ok := strings.CutPrefix(s, "Lossless[int]("); ok && strings.HasSuffix(rest, ")") {
		return rest[:len(rest)-1]
	}
	return s
}

// indexValue is a value as an index step prints one: a bare local.
func indexValue(s string) string {
	s = boundValue(s)
	for _, w := range []string{"copy ", "move "} {
		if rest, ok := strings.CutPrefix(s, w); ok && strings.HasPrefix(rest, "_") {
			return rest
		}
	}
	return s
}

func renumber(line string, name func(mir.LocalID) string) string {
	var out strings.Builder
	at := 0
	eachLocal(line, func(l mir.LocalID, start, end int) {
		out.WriteString(line[at:start] + name(l))
		at = end
	})
	return out.String() + line[at:]
}
