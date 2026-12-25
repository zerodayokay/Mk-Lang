// Why: a round over a big package proposes thousands of edits, and a few may
// not hold. To try them one by one would cost a recompilation each, and on the
// standard library a recompilation is seconds.
//
// What: canonicalRun.prove, which keeps the edits of a round that hold, and
// its parts: itemIndex, which says in which top-level declaration a position
// lies before and after a set of edits, and prover.
//
// How: an edit inside a body is judged by its own declaration: a rewrite that
// is wrong there is an error there, or changes that body's middle form. So
// every declaration has its own search, and one recompilation serves them all:
// it tries one set of edits per declaration, the sets of the declarations at
// fault are halved, and the others wait unchanged. A set is kept only by a
// recompilation that is clean as a whole, because an error of an early phase
// hides those of a later one. An error in a declaration that has no edit on
// trial names nobody, and then the declarations are searched in two halves.

package driver

import (
	"slices"
	"sort"
	"strconv"
	"strings"

	"mk/internal/mir"
	"mk/internal/source"
	"mk/internal/types"
)

// itemRef is a top-level declaration: its file and its place in it.
type itemRef struct {
	path string
	n    int
}

// itemIndex holds where each file's top-level declarations start.
type itemIndex map[string][]uint32

// itemIndex is the index of the subject's files as the session read them.
func (s *Session) itemIndex(res Result, ov *overlay) itemIndex {
	out := itemIndex{}
	for _, m := range s.subjectMods() {
		for _, f := range m.files {
			if f.src == nil || f.ast == nil {
				continue
			}
			path := s.osPath(res.Sources, f.src.ID, ov)
			if path == "" {
				continue
			}
			starts := make([]uint32, 0, len(f.ast.Items))
			for _, it := range f.ast.Items {
				starts = append(starts, it.Span().Start)
			}
			slices.Sort(starts)
			out[path] = starts
		}
	}
	return out
}

// at is the declaration at off; false before the first and in unknown files.
func (x itemIndex) at(path string, off uint32) (itemRef, bool) {
	starts := x[path]
	n := sort.Search(len(starts), func(i int) bool { return starts[i] > off })
	return itemRef{path, n - 1}, n > 0
}

// after is the index of the text with set applied: no edit adds or removes a
// declaration.
func (x itemIndex) after(set []fixCand) itemIndex {
	moves := movesOf(set)
	out := make(itemIndex, len(x))
	for path, starts := range x {
		if moves.files[path] == nil {
			out[path] = starts
			continue
		}
		moved := make([]uint32, len(starts))
		for i, off := range starts {
			moved[i] = moves.at(path, off).off
		}
		out[path] = moved
	}
	return out
}

// bodiesOf are the normal forms of the bodies in each wanted declaration.
func (s *Session) bodiesOf(res Result, ov *overlay, x itemIndex, want map[itemRef]bool) map[itemRef]string {
	type part struct{ key, text string }
	parts := map[itemRef][]part{}
	s.eachBody(func(it *types.Item, p *mir.Printer, b *mir.Body) {
		path := s.osPath(res.Sources, it.Span.File, ov)
		if path == "" {
			return
		}
		if r, ok := x.at(path, it.Span.Start); ok && want[r] {
			parts[r] = append(parts[r], part{it.Key.String(), normalBody(p, b, s.onlyFormats)})
		}
	})
	out := make(map[itemRef]string, len(parts))
	for r, ps := range parts {
		slices.SortFunc(ps, func(a, b part) int { return strings.Compare(a.key, b.key) })
		h := source.NewHasher("mk.driver.fixbodies.v1")
		for _, p := range ps {
			h.String(p.text)
		}
		sum := h.Sum()
		out[r] = string(sum[:])
	}
	return out
}

// prover is the search of one round's pass.
type prover struct {
	r     *canonicalRun
	text  map[string]string // the overlay before the pass
	items itemIndex
	same  bool
	want  map[itemRef]bool
	// joined names one declaration for all those that one candidate edits:
	// they are kept or refused together.
	joined map[itemRef]itemRef
	was    map[itemRef]string // the normal forms before the pass, under same
	// queue holds each declaration's sets still to try, the next one last.
	queue map[itemRef][][]fixCand
	kept  []fixCand
	tries int
	// at is the number of kept candidates that res and cur were checked
	// with; -1 when they are gone.
	at  int
	res Result
	cur *Session
	// recheck is try; a test puts its own there.
	recheck func(set []fixCand) (bad map[itemRef]bool, blind bool, err error)
}

// maxProveTries bounds the recompilations of one pass. What is not decided by
// then is left as it was.
const maxProveTries = 120

// prove applies the candidates that hold and returns them. It leaves the
// overlay with them applied, and r.cur the session of that text, or nil when
// it has to be checked again.
func (r *canonicalRun) prove(cands []fixCand, same bool) ([]fixCand, error) {
	pv := &prover{r: r, text: r.ov.snapshot(), items: r.cur.itemIndex(r.res, r.ov), same: same,
		want: map[itemRef]bool{}, queue: map[itemRef][][]fixCand{}, at: -1}
	pv.recheck = pv.try
	pv.join(cands)
	for _, c := range cands {
		ref, _ := pv.items.at(c.path, c.edits[0].Span.Start) // a file with no index (pkg.mk) is one declaration
		ref = pv.lead(ref)
		if pv.queue[ref] == nil {
			pv.queue[ref] = [][]fixCand{nil}
		}
		pv.queue[ref][0] = append(pv.queue[ref][0], c)
	}
	if same {
		pv.was = r.cur.bodiesOf(r.res, r.ov, pv.items, pv.want)
	}
	// One session at a time.
	r.cur, r.res = nil, Result{}
	refs := make([]itemRef, 0, len(pv.queue))
	for ref := range pv.queue {
		refs = append(refs, ref)
	}
	slices.SortFunc(refs, func(a, b itemRef) int {
		if a.path != b.path {
			return strings.Compare(a.path, b.path)
		}
		return a.n - b.n
	})
	err := pv.solve(refs)
	r.ov.restore(pv.text)
	if err != nil {
		return nil, err
	}
	r.ov.apply(pv.kept)
	if pv.at == len(pv.kept) {
		r.res, r.cur = pv.res, pv.cur
	}
	in := editsOf(pv.kept)
	for _, c := range cands {
		if !in[&c.edits[0]] {
			r.refused[candKey(pv.text[c.path], c)] = true
		}
	}
	return pv.kept, nil
}

// join marks the declarations the candidates edit, and joins those of one
// candidate.
func (pv *prover) join(cands []fixCand) {
	pv.joined = map[itemRef]itemRef{}
	for _, c := range cands {
		first, _ := pv.items.at(c.path, c.edits[0].Span.Start)
		for _, e := range c.edits {
			ref, _ := pv.items.at(c.path, e.Span.Start)
			pv.want[ref] = true
			if a, b := pv.lead(first), pv.lead(ref); a != b {
				pv.joined[b] = a
			}
		}
	}
}

// lead is the declaration that stands for ref.
func (pv *prover) lead(ref itemRef) itemRef {
	for {
		to, ok := pv.joined[ref]
		if !ok {
			return ref
		}
		ref = to
	}
}

// solve decides the sets of refs.
func (pv *prover) solve(refs []itemRef) error {
	for {
		var trial []fixCand
		var active []itemRef
		for _, ref := range refs {
			if q := pv.queue[ref]; len(q) > 0 {
				active = append(active, ref)
				trial = append(trial, q[len(q)-1]...)
			}
		}
		if len(active) == 0 || pv.tries == maxProveTries {
			return nil
		}
		pv.tries++
		bad, blind, err := pv.recheck(append(slices.Clone(pv.kept), trial...))
		if err != nil {
			return err
		}
		if len(bad) == 0 && !blind {
			pv.kept = append(pv.kept, trial...)
			pv.at = len(pv.kept)
			for _, ref := range active {
				pv.queue[ref] = pv.queue[ref][:len(pv.queue[ref])-1]
			}
			continue
		}
		pv.res, pv.cur, pv.at = Result{}, nil, -1
		found := false
		for _, ref := range active {
			if bad[ref] || len(active) == 1 { // one alone is at fault wherever the error is
				pv.halve(ref)
				found = true
			}
		}
		if found {
			continue
		}
		if err := pv.solve(active[:len(active)/2]); err != nil {
			return err
		}
		return pv.solve(active[len(active)/2:])
	}
}

// halve replaces the declaration's set on trial by its halves, or drops it
// when it is one candidate with no parts.
func (pv *prover) halve(ref itemRef) {
	q := pv.queue[ref]
	set := q[len(q)-1]
	q = q[:len(q)-1]
	if len(set) > 1 {
		q = append(q, set[len(set)/2:], set[:len(set)/2])
	} else if len(set[0].parts) > 0 {
		q = append(q, set[0].parts)
	}
	pv.queue[ref] = q
}

// try recompiles with set. bad are the declarations with an error or a changed
// middle form; blind says that something is wrong at no known place.
func (pv *prover) try(set []fixCand) (bad map[itemRef]bool, blind bool, err error) {
	pv.res, pv.cur, pv.at = Result{}, nil, -1
	pv.r.ov.restore(pv.text)
	pv.r.ov.apply(set)
	res, ns, err := pv.r.check()
	if err != nil {
		return nil, false, err
	}
	why := "" // the first reason, for the progress line
	defer func() {
		pv.r.say("  recheck %d: %d edits, %d declarations refused%s", pv.tries, len(set), len(bad), why)
	}()
	bad = map[itemRef]bool{}
	now := pv.items.after(set)
	if len(res.Report.Diags) > 0 {
		d := res.Report.Diags[0].Diag
		why = ": " + posText(res, d.At) + " " + d.Code.String()
	}
	for _, e := range res.Report.Diags {
		path := ns.osPath(res.Sources, e.Diag.At.File, pv.r.ov)
		if ref, ok := now.at(path, e.Diag.At.Start); ok {
			bad[pv.lead(ref)] = true
		} else {
			blind = true
		}
	}
	if len(res.Report.Diags) == 0 {
		if pv.same {
			is := ns.bodiesOf(res, pv.r.ov, now, pv.want)
			for ref := range pv.want {
				if is[ref] != pv.was[ref] {
					bad[pv.lead(ref)] = true
					if l, _ := lineColOf(pv.text[ref.path], pv.items[ref.path][max(ref.n, 0)]); why == "" {
						why = ": " + ref.path + ":" + strconv.Itoa(l) + " would do something else"
					}
				}
			}
		}
		if len(bad) == 0 {
			pv.res, pv.cur = res, ns
		}
	}
	return bad, blind, nil
}

// candKey tells a candidate from others in a later pass, when offsets have
// moved: its reason and the line it is on.
func candKey(text string, c fixCand) string {
	at := min(int(c.edits[0].Span.Start), len(text))
	from := strings.LastIndexByte(text[:at], '\n') + 1
	to := len(text)
	if i := strings.IndexByte(text[at:], '\n'); i >= 0 {
		to = at + i
	}
	return c.path + "\x00" + c.applied.Why + "\x00" + text[from:to]
}

// fresh leaves out the candidates an earlier pass refused.
func (r *canonicalRun) fresh(cands []fixCand) []fixCand {
	if len(r.refused) == 0 {
		return cands
	}
	var out []fixCand
	for _, c := range cands {
		r.ov.mu.Lock()
		text := r.ov.files[c.path]
		r.ov.mu.Unlock()
		if !r.refused[candKey(text, c)] {
			out = append(out, c)
		}
	}
	return out
}
