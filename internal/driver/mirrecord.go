// Why: `Print(w, "{line}", (line: r.line))` and `Print(w, "{r.line}")` are one
// program, but the record between the values and the calls that print them has
// a field `line` in one and `r.line` in the other, and fields are kept in the
// order of their names.
//
// What: formatRecords, the step of normalBody that writes the record of an
// expanded format without its field names.
//
// How: a temporary that gets a record once and is then only lent field by
// field, `&_3.1`, is a list of values: nothing can read a name of it. So a
// field is called by the value it got, `&_3{copy _2.1}`, the values are listed
// in the order of their text, a value lent twice once, and a part of a copied
// field, `&_3.0.1` or `&(*_3.0).1` through a shared reference, which nothing
// can write to meanwhile, is a copy of that part. The address of such a field,
// through std.raw's Of and PtrCast, is written where it is used (pointer),
// since the addresses are taken in the order of the fields. A call that goes
// through the runner's tables names each value by its place in one of them;
// formatTables puts that table in the order the holes first name it.
// They are read at the one place either way. The record may first be copied
// whole into one other such temporary, as the expansion does. One that goes
// to a function of Print's shape is mirforward.go's; one that goes anywhere
// else as a whole, where its names can be asked for, stays as it is.

package driver

import (
	"slices"
	"strconv"
	"strings"

	"mk/internal/mir"
	"mk/internal/types"
)

func (n *bodyLines) formatRecords() {
	type at struct {
		block, line int
		def         bool // it sets the local
	}
	var recs []at
	for b := range n.b.Blocks {
		for k := range n.b.Blocks[b].Stmts {
			st := &n.b.Blocks[b].Stmts[k]
			if st.Kind == mir.StAssign && st.Rvalue.Kind == mir.RvAggregate && st.Rvalue.Agg == mir.AggRecord && n.setsTemp(st) {
				recs = append(recs, at{b, k, true})
			}
		}
	}
	if len(recs) == 0 {
		return
	}
	// The places that name each local, its scope's end aside.
	names := map[mir.LocalID][]at{}
	for b := range n.blocks {
		for k, line := range n.blocks[b] {
			if n.stmt(b, k) == nil || n.stmt(b, k).Kind != mir.StScopeEnd {
				eachLocal(line, func(l mir.LocalID, start, end int) {
					names[l] = append(names[l], at{b, k, isDef(line, start, end)})
				})
			}
		}
	}
	// reads are the places that read l, which def sets; false when anything
	// else sets it.
	reads := func(l mir.LocalID, def at) ([]at, bool) {
		var out []at
		for _, a := range names[l] {
			if a == def {
				continue
			}
			if st := n.stmt(a.block, a.line); a.def || st != nil && (st.Kind != mir.StAssign || st.Place.Local == l) {
				return nil, false
			}
			out = append(out, a)
		}
		return out, true
	}
	for _, def := range recs {
		st := n.stmt(def.block, def.line)
		ops := n.b.Operands[st.Rvalue.Ops.Start:st.Rvalue.Ops.End()]
		l := st.Place.Local
		uses, ok := reads(l, def)
		var whole *at
		if ok && len(uses) == 1 {
			c := n.stmt(uses[0].block, uses[0].line)
			if c == nil {
				if vals, ok := n.forward(uses[0].block, st, ops); ok {
					n.setRecord(def.block, def.line, l, vals)
				}
				continue
			}
			if a := c.Rvalue.A; c.Rvalue.Kind == mir.RvUse && a.Kind == mir.OpCopy && a.Place.Proj.Len == 0 && n.setsTemp(c) {
				whole, l = &at{uses[0].block, uses[0].line, true}, c.Place.Local
				uses, ok = reads(l, *whole)
			}
		}
		if !ok {
			continue
		}
		var vals, lends []string
		lent := make([]bool, len(ops))
		for _, u := range uses {
			s := n.stmt(u.block, u.line)
			if s == nil {
				ok = false
				break
			}
			field, path, isPart := n.lentPart(s, l)
			if !isPart || field >= len(ops) || path != "" && ops[field].Kind != mir.OpCopy {
				ok = false
				break
			}
			lent[field] = true
			v := n.operand(ops[field]) + path
			if rest, through := strings.CutPrefix(path, "*"); through { // of what the field refers to
				if n.p.Types.Get(n.b.OperandType(ops[field])).Kind != types.KRef {
					ok = false
					break
				}
				v = "copy (*" + n.p.PlaceString(n.b, ops[field].Place) + ")" + rest
			}
			if !slices.Contains(vals, v) {
				vals = append(vals, v)
			}
			lends = append(lends, "&_"+strconv.Itoa(int(l))+"{"+v+"}")
		}
		if !ok {
			continue
		}
		for i, u := range uses {
			line := n.blocks[u.block][u.line]
			n.blocks[u.block][u.line] = line[:strings.Index(line, " = ")+3] + lends[i]
		}
		for i, o := range ops {
			if !lent[i] {
				vals = append(vals, n.operand(o))
			}
		}
		if whole != nil {
			n.blocks[whole.block][whole.line] = "    nop"
		}
		n.setRecord(def.block, def.line, l, vals)
	}
}

// between separates the values of a record; no printed constant holds it.
const between = "\x00"

// sortRecord puts the values of a record's line in the order of their text,
// once the locals have the numbers write gives them.
func sortRecord(line string) string {
	head, vals, ok := strings.Cut(line, " = record(")
	if !ok || !strings.Contains(vals, between) {
		return line
	}
	vs := strings.Split(strings.TrimSuffix(vals, ")"), between)
	slices.Sort(vs)
	return head + " = record(" + strings.Join(vs, ", ") + ")"
}

// setRecord writes the statement that makes l as a list of values.
func (n *bodyLines) setRecord(b, k int, l mir.LocalID, vals []string) {
	name := "_" + strconv.Itoa(int(l))
	n.blocks[b][k] = "    " + name + " = record(" + strings.Join(vals, between) + ")"
	n.lets[l] = "  let " + name + ": record // temp"
}

// formatTables orders the [N]FmtArg of each call that prints by the pieces of
// its text, whose second field is an index into it.
func (n *bodyLines) formatTables() {
	// sets is the one statement that sets each temporary, nil when there are
	// more; reads counts the operands and borrows that name one.
	type place struct {
		st          *mir.Statement
		block, line int
	}
	sets := map[mir.LocalID]*place{}
	reads := map[mir.LocalID]int{}
	for b := range n.blocks {
		for k, line := range n.blocks[b] {
			st := n.stmt(b, k)
			if st != nil && st.Kind == mir.StScopeEnd {
				continue
			}
			eachLocal(line, func(l mir.LocalID, start, end int) {
				if !isDef(line, start, end) {
					reads[l]++
				} else if _, again := sets[l]; again || st == nil || st.Kind != mir.StAssign || !n.setsTemp(st) {
					sets[l] = nil
				} else {
					sets[l] = &place{st, b, k}
				}
			})
		}
	}
	// items are the parts of the array of core struct name that op lends whole.
	items := func(op mir.Operand, name string) (*place, []*place) {
		if op.Kind != mir.OpCopy || op.Place.Proj.Len != 0 {
			return nil, nil
		}
		lend := sets[op.Place.Local]
		if lend == nil || reads[op.Place.Local] != 1 || lend.st.Rvalue.Kind != mir.RvSlice || lend.st.Rvalue.HasLo || lend.st.Rvalue.HasHi || lend.st.Rvalue.Place.Proj.Len != 0 {
			return nil, nil
		}
		arr := lend.st.Rvalue.Place.Local
		at := sets[arr]
		if at == nil || reads[arr] != 1 || at.st.Rvalue.Kind != mir.RvAggregate || at.st.Rvalue.Agg != mir.AggArray {
			return nil, nil
		}
		var out []*place
		for _, o := range n.b.Operands[at.st.Rvalue.Ops.Start:at.st.Rvalue.Ops.End()] {
			if o.Kind != mir.OpCopy || o.Place.Proj.Len != 0 || reads[o.Place.Local] != 1 {
				return nil, nil
			}
			p := sets[o.Place.Local]
			if p == nil || !n.isCore(&p.st.Rvalue, name) {
				return nil, nil
			}
			out = append(out, p)
		}
		return at, out
	}
	for b := range n.b.Blocks {
		t := &n.b.Blocks[b].Term
		if t.Kind != mir.TermCall {
			continue
		}
		var table *place
		var vals, pieces []*place
		for _, a := range n.b.Args[t.Args.Start:t.Args.End()] {
			if at, ps := items(a.Operand, "FmtArg"); at != nil {
				table, vals = at, ps
			} else if at, ps := items(a.Operand, "FmtPiece"); at != nil {
				pieces = ps
			}
		}
		if table == nil || pieces == nil {
			continue
		}
		index := func(p *place) *mir.Operand { return &n.b.Operands[p.st.Rvalue.Ops.Start+1] }
		rank := map[uint64]int{}
		var order []uint64
		ok := true
		for _, p := range pieces {
			i := index(p)
			ok = ok && p.st.Rvalue.Ops.Len == 3 && i.Kind == mir.OpImm
			if _, seen := rank[i.Bits]; ok && !seen && i.Bits < uint64(len(vals)) {
				rank[i.Bits] = len(order)
				order = append(order, i.Bits)
			}
		}
		if !ok || len(order) != len(vals) {
			continue
		}
		for _, p := range pieces {
			i := index(p)
			if r, named := rank[i.Bits]; named { // a piece with no value has -1
				old := n.operand(*i)
				now := strings.TrimSuffix(old, strconv.FormatUint(i.Bits, 10)) + strconv.Itoa(r)
				line := n.blocks[p.block][p.line]
				at := strings.LastIndex(line, ", "+old+", ")
				n.blocks[p.block][p.line] = line[:at+2] + now + line[at+2+len(old):]
			}
		}
		ops := n.b.Operands[table.st.Rvalue.Ops.Start:table.st.Rvalue.Ops.End()]
		var put []string
		for _, i := range order {
			put = append(put, n.operand(ops[i]))
		}
		line := n.blocks[table.block][table.line]
		n.blocks[table.block][table.line] = strings.TrimSuffix(line, strings.Join(n.operandStrings(ops), ", ")+")") + strings.Join(put, ", ") + ")"
	}
}

// operand is o as mir.Printer prints it.
func (n *bodyLines) operand(o mir.Operand) string {
	switch o.Kind {
	case mir.OpCopy:
		return "copy " + n.p.PlaceString(n.b, o.Place)
	case mir.OpMove:
		return "move " + n.p.PlaceString(n.b, o.Place)
	case mir.OpConst:
		return "const " + n.p.Types.TypeString(o.Type, nil) + " " + n.p.Types.ConstString(o.Const)
	}
	return n.p.Types.TypeString(o.Type, nil) + " " + strconv.FormatUint(o.Bits, 10)
}

func (n *bodyLines) operandStrings(ops []mir.Operand) []string {
	var out []string
	for _, o := range ops {
		out = append(out, n.operand(o))
	}
	return out
}

// isCore reports whether rv makes a value of std.core's struct name.
func (n *bodyLines) isCore(rv *mir.Rvalue, name string) bool {
	return rv.Kind == mir.RvAggregate && rv.Agg == mir.AggStruct && n.p.Items != nil && n.p.Items.Get(rv.Item).Key.String() == "std.core."+name
}

// pointer is the carried form of a call of std.raw's Of or PtrCast, which only
// say an address in another type.
func (n *bodyLines) pointer(t *mir.Terminator, line string) (*carried, bool) {
	if t.Kind != mir.TermCall || t.HasErr || t.Spawn != mir.NoLocal || t.Callee.Kind != mir.CallDirect || n.p.Items == nil ||
		t.Dest.Proj.Len != 0 || n.b.Locals[t.Dest.Local].Kind != mir.LocalTemp {
		return nil, false
	}
	if k := n.p.Items.Get(t.Callee.Fn.Item).Key.String(); k != "std.raw.Of" && k != "std.raw.PtrCast" {
		return nil, false
	}
	_, text, _ := strings.Cut(line, " = call ")
	text = text[:strings.LastIndex(text, " -> ")]
	return &carried{alias: mir.NoLocal, text: text, leaves: localsIn(text)}, true
}

// stmt is statement k of block b, nil for its terminator.
func (n *bodyLines) stmt(b, k int) *mir.Statement {
	if k < len(n.b.Blocks[b].Stmts) {
		return &n.b.Blocks[b].Stmts[k]
	}
	return nil
}

// setsTemp reports whether st sets the whole of a temporary.
func (n *bodyLines) setsTemp(st *mir.Statement) bool {
	return st.Place.Proj.Len == 0 && n.b.Locals[st.Place.Local].Kind == mir.LocalTemp
}

// lentPart is the field of l, and the projections after it, whose shared
// borrow is all st holds of l.
func (n *bodyLines) lentPart(st *mir.Statement, l mir.LocalID) (field int, path string, ok bool) {
	rv := &st.Rvalue
	if rv.Kind != mir.RvRef || rv.Borrow != mir.Shared || rv.Origin != mir.OriginPlain || rv.Place.Local != l || rv.Place.Proj.Len == 0 {
		return 0, "", false
	}
	for i, pr := range n.b.Proj(rv.Place) {
		if i == 1 && pr.Kind == mir.ProjDeref {
			path = "*"
			continue
		}
		if pr.Kind != mir.ProjField || pr.FieldLoop {
			return 0, "", false
		}
		if i == 0 {
			field = int(pr.A)
		} else {
			path += "." + strconv.Itoa(int(pr.A))
		}
	}
	return field, path, true
}
