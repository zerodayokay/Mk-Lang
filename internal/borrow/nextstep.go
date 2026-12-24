// Why: a conflict names a place, a loan and a holder, and the reader still
// has to work out what to do: which value to let go of, whether copying it
// helps, and what a flow clause asks of a caller.
//
// What: nextStepAlt (the try line of E0501, E0502 and E0504), heldBy (a
// holder as the message names it, a temporary by its expression), laterUse
// (a holder's next use past the end of the block), and callerCost and
// mergedCost (what one or two `into` clauses cost a caller).
//
// How: only named locals and parameters get a try line, since a temporary
// has no other use to move. Copying is suggested only for a value that can
// be copied and holds no loan of its own. Nothing here decides an error: it
// words one the checker has already found.

package borrow

import (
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
	if ri.kind != rkTemp && ri.kind != rkSlot || ri.local == mir.NoLocal || int(ri.local) >= len(c.body.Locals) ||
		c.body.Locals[ri.local].Kind != mir.LocalTemp {
		return name
	}
	text := strings.Join(strings.Fields(c.tempText(holder)), " ")
	if text == "" || len(text) > maxMadeBy || strings.Contains(text, "`") {
		return name
	}
	if !strings.ContainsAny(text, " ([") {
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
