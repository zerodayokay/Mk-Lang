// Why: a conflict names a place, a loan and a holder, and the reader still
// has to work out what to do: which value to let go of, whether copying it
// helps, and what a flow clause asks of a caller.
//
// What: nextStepAlt (the try line of E0501, E0502 and E0504), heldBy (a
// holder as the message names it, a temporary by its expression), laterUse
// (a holder's next use past the end of the block), and callerCost and
// mergedCost (what one or two `into` clauses cost a caller); and for a value
// still on its way into its place, valueStep, literalStep and assignStep (why
// its statement conflicts with it, and what to write instead).
//
// How: only named locals and parameters get a try line, since a temporary
// has no other use to move; a value joined into a literal or assigned gets
// one from the statement's form. Copying is suggested only for a value that can
// be copied and holds no loan of its own. Nothing here decides an error: it
// words one the checker has already found.

package borrow

import (
	"slices"
	"strings"

	"mk/internal/diag"
	"mk/internal/mir"
	"mk/internal/types"
)

// maxMadeBy is the longest expression text a message quotes.
const maxMadeBy = 40

// nextStepAlt completes a conflict with loan l, live through holder: the
// holder is to be done with first, or, where that ends the loan, the value
// it points at copied out.
func (c *checker) nextStepAlt(d *diag.Diagnostic, st *state, l loanID, holder rootID) {
	ri := &c.roots[holder]
	if ri.kind != rkUser && ri.kind != rkParam || c.tab == nil ||
		ri.local == mir.NoLocal || int(ri.local) >= len(c.body.Locals) || c.symbol(c.body.Locals[ri.local].Name) == "" ||
		ri.kind == rkParam && c.hiddenParam(ri.param) {
		return
	}
	name, place := "`"+c.rootName(holder)+"`", "`"+c.loanPlace(l)+"`"
	if c.loans[l].excl {
		d.Alt("finish using " + name + ", which borrows " + place + " exclusively, before this")
		return
	}
	ty := c.tab.Get(ri.typ)
	slice := ty.Kind == types.KSlice || ty.Kind == types.KMutSlice
	reaches := ", which points into "
	direct := c.sets.has(c.held(st, holder), uint32(l))
	if !direct {
		reaches = ", which leads to "
	}
	finish := "finish using " + name + reaches + place + ", before this"
	switch {
	case ty.Kind == types.KRef && c.copies(ty.Elem):
		finish += ", or first copy the value out: `*" + c.rootName(holder) + "`"
	case slice && c.copies(ty.Elem):
		finish += ", or first copy the elements you need out of it"
	case !direct:
		finish += "; a copy of what it holds refers to " + place + " too"
	case !slice && ty.Kind != types.KRef && c.w.plain(ri.typ):
		finish += "; a copy of it holds the same reference"
	}
	d.Alt(finish)
}

// copies reports whether a value of type t can be copied and holds no loan,
// so that a copy is free of the loan it was read through.
func (c *checker) copies(t types.TypeID) bool {
	return c.w.plain(t) && !c.w.carrier(t)
}

// heldBy names holder in a conflict's message: a named root by its name, and
// a temporary by the short text of the expression that made it. A temporary
// that only borrows a place is "a borrow of" it, since the place alone would
// read as its own holder.
func (c *checker) heldBy(holder rootID) string {
	ri := &c.roots[holder]
	name := c.rootName(holder)
	if ri.kind != rkTemp && ri.kind != rkSlot && ri.kind != rkValue || ri.local == mir.NoLocal || int(ri.local) >= len(c.body.Locals) ||
		c.body.Locals[ri.local].Kind != mir.LocalTemp {
		return name
	}
	text := strings.Join(strings.Fields(c.tempText(holder)), " ")
	if text == "" || len(text) > maxMadeBy || strings.Contains(text, "`") {
		return name
	}
	if !strings.ContainsAny(text, " ([&") {
		return "a borrow of `" + text + "`"
	}
	return "`" + text + "`"
}

// laterUse is the span of root r's nearest use in a block after b, along the
// paths on which r is not assigned first, or NoSpan.
func (c *checker) laterUse(r rootID, b mir.BlockID) mir.SpanID {
	seen := map[mir.BlockID]bool{}
	queue := c.body.Successors(b, nil)
	for len(queue) > 0 {
		b, queue = queue[0], queue[1:]
		if seen[b] || !c.liveBefore(r, b, 0) {
			continue
		}
		seen[b] = true
		if u := c.nextUse(r, b, 0); u != mir.NoSpan {
			return u
		}
		queue = c.body.Successors(b, queue)
	}
	return mir.NoSpan
}

// callerCost says what the clause that stores loan l into parameter p asks
// of a caller, or "" when both are the same parameter.
func (c *checker) callerCost(l loanID, p types.ParamIndex) string {
	s, lo := c.env.Sig, &c.loans[l]
	if lo.param == p || lo.param == types.NoParam || int(lo.param) > len(s.Params) {
		return ""
	}
	verb := "change"
	if lo.excl {
		verb = "use"
	}
	what := "what `" + sigParam(c, s, lo.param) + "` refers to"
	if lo.inner || lo.tag != nil {
		what = "what the references in `" + sigParam(c, s, lo.param) + "` refer to"
	}
	return costHead + verb + " " + what + " while `" + sigParam(c, s, p) + "` is in use"
}

// costHead starts callerCost's text, so that mergeStoreFix can join two.
const costHead = "; a caller then cannot "

// mergedCost is the caller's cost of two clauses, from the reasons of their
// fixes.
func mergedCost(a, b string) string {
	_, a, _ = strings.Cut(a, costHead)
	_, b, _ = strings.Cut(b, costHead)
	switch {
	case a == "" && b == "":
		return ""
	case a == "" || a == b:
		return costHead + b
	case b == "" || strings.Contains(a, b):
		return costHead + a
	}
	return costHead + a + ", or " + b
}

// valueStep completes a conflict of access col of path p with loan l when its
// holder is a value the statement at ctx itself uses: one joined into the
// same literal, or the one being assigned. It adds the cause to the message
// and the next step as try lines, and reports whether it applied.
func (c *checker) valueStep(d *diag.Diagnostic, ctx *stmtCtx, p pathID, col column, l loanID, holder rootID) bool {
	ri := &c.roots[holder]
	if col == colWrite && ri.kind == rkValue {
		c.assignStep(d, p, l, ri.local)
		return true
	}
	if col == colWrite && !ctx.term && ri.local != mir.NoLocal && c.assignsHeld(&c.body.Blocks[ctx.b].Stmts[ctx.i], ri.local) {
		c.assignStep(d, p, l, ri.local)
		return true
	}
	if ctx.term || col != colRead && col != colMove || ri.local == mir.NoLocal || c.tab == nil {
		return false
	}
	s := &c.body.Blocks[ctx.b].Stmts[ctx.i]
	if s.Kind != mir.StAssign || s.Rvalue.Kind != mir.RvAggregate {
		return false
	}
	ops := c.body.Operands[s.Rvalue.Ops.Start:s.Rvalue.Ops.End()]
	from, at := -1, -1
	for i, o := range ops {
		switch {
		case movedWhole(o) && o.Place.Local == ri.local:
			from = i
		case at < 0 && (o.Kind == mir.OpCopy || o.Kind == mir.OpMove) && c.paths.ofPlace(c.body, c.tab, o.Place) == p:
			at = i
		}
	}
	if from < 0 || at < 0 {
		return false
	}
	c.literalStep(d, ctx, &s.Rvalue, p, col, l, from, at)
	return true
}

// assignsHeld reports whether s assigns the value of local h, or a literal
// that a value the statement made in h is joined into. The holder is then not
// done with before s: s is its use.
func (c *checker) assignsHeld(s *mir.Statement, h mir.LocalID) bool {
	whole := func(o mir.Operand) bool {
		return (o.Kind == mir.OpMove || o.Kind == mir.OpCopy) && o.Place.Local == h && o.Place.Proj.Len == 0
	}
	if s.Kind != mir.StAssign {
		return false
	}
	switch s.Rvalue.Kind {
	case mir.RvUse:
		return whole(s.Rvalue.A)
	case mir.RvAggregate:
		return c.body.Locals[h].Kind == mir.LocalTemp &&
			slices.ContainsFunc(c.body.Operands[s.Rvalue.Ops.Start:s.Rvalue.Ops.End()], whole)
	}
	return false
}

// literalStep is valueStep for literal rv, whose operand from holds loan l
// and whose operand at reads or moves p. The read can come first: in a field
// written earlier when the borrow is made inside the literal too, and in a
// local before that borrow always. An owner moved in has no such order.
func (c *checker) literalStep(d *diag.Diagnostic, ctx *stmtCtx, rv *mir.Rvalue, p pathID, col column, l loanID, from, at int) {
	place := c.placeString(p)
	other, named := c.literalField(rv, from)
	field, _ := c.literalField(rv, at)
	part := "element"
	if named {
		part = "field"
	}
	d.Message += ": another " + part + " of the same literal borrows `" + c.loanPlace(l) + "`"
	if col == colMove {
		step := "one literal cannot own `" + place + "` and hold a reference into it: "
		if named && c.written(p) {
			step += "keep the reference out of it, and borrow from field `" + field + "` once the literal has a name"
		} else {
			step += "make the reference once the literal has a name"
		}
		d.Alt(step)
		return
	}
	if !c.copies(c.paths.get(p).typ()) {
		return
	}
	what, read := "`"+place+"`", "`"+field+": "+place+"`"
	if !c.written(p) {
		what, read = "the value it reads", "field `"+field+"`"
	}
	loan, stmt := c.body.Span(c.loans[l].site), c.body.Span(ctx.span)
	switch {
	case loan.File != stmt.File || loan.Start < stmt.Start || loan.End > stmt.End:
		d.Alt("copy " + what + " to a local before the borrow is made, and use the copy here")
	case named:
		d.Alt("write " + read + " before `" + other + "`, since fields are evaluated as written, or copy " + what + " to a local before this statement")
	default:
		d.Alt("copy " + what + " to a local before this statement")
	}
}

// literalField is the name of operand i of literal rv; false for one whose
// operands have no names.
func (c *checker) literalField(rv *mir.Rvalue, i int) (string, bool) {
	var fields []types.FieldDecl
	switch rv.Agg {
	case mir.AggRecord, mir.AggStruct:
		return c.fieldName(rv.Type, uint32(i)), true
	case mir.AggEnum:
		if e, ok := c.tab.Items().Get(rv.Item).Decl.(*types.EnumDecl); ok && int(rv.Variant) < len(e.Variants) {
			fields = e.Variants[rv.Variant].Fields
		}
	case mir.AggError:
		if e, ok := c.tab.Items().Get(rv.Item).Decl.(*types.ErrorDecl); ok {
			fields = e.Fields
		}
	}
	if i >= len(fields) {
		return "", false
	}
	return c.symbol(fields[i].Name), true
}

// written reports whether placeString(p) is source text: rooted at a name,
// with no element left out.
func (c *checker) written(p pathID) bool {
	switch c.roots[c.paths.get(p).root].kind {
	case rkUser, rkParam:
		return c.placeString(p) != "" && !strings.Contains(c.placeString(p), "[_]")
	}
	return false
}

// assignStep is valueStep for a value, moved from local from or made by the
// statement, that is assigned to p and holds loan l of what p holds now.
func (c *checker) assignStep(d *diag.Diagnostic, p pathID, l loanID, from mir.LocalID) {
	if from == mir.NoLocal { // the message has just named the value
		d.Message += ", which borrows the place it replaces"
	} else {
		d.Message += ": the value being assigned borrows the place it replaces"
	}
	if !c.written(p) {
		return
	}
	place, pi := c.placeString(p), c.paths.get(p)
	if from != mir.NoLocal && c.body.Locals[from].Kind != mir.LocalTemp {
		d.Alt("use `" + c.rootName(rootID(from)) + "` from here on, and leave `" + place + "` as it is")
	} else if len(pi.steps) == pi.derefs {
		d.Alt("give the new value a variable of its own, and leave `" + place + "` as it is")
	}
	if lp := c.loans[l].place; lp != noPath && pi.derefs == 0 && c.written(lp) && c.w.plain(c.paths.get(lp).typ()) {
		d.Alt("copy `" + c.placeString(lp) + "` to a variable that lives as long as `" + c.rootName(pi.root) + "`, and borrow the copy")
	}
}
