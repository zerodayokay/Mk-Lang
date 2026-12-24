// Why: rejecting `list.Push(list[0])`, or running an operand after the
// borrow it precedes, breaks the order doc/memory.md R13 promises, and a
// table of known shapes does not find the next one.
//
// What: TestR13_DirectMatchesExplicit, TestR13_LaterUseIsRejected,
// TestR13_WrongOrderIsSeen and FuzzR13DirectMatchesExplicit over the
// programs of r13prog_test.go; r13Judge, which gives a printable r13Result, and r13Minimise.
//
// How: both forms of a program are checked in one module by the corpus
// session, with the real std, and run by the evaluator in its tagged mode,
// which also reports a use of memory a loan should have protected. The two
// must draw the same set of codes, and must end the same way: the same
// value, which folds every local and the effect log, or the same panic (for
// bounds, of the same place). The tests count what they compared, so a generator
// that stops producing a construct fails instead of passing on nothing.

package corpus

import (
	"fmt"
	"slices"
	"strings"
	"sync"
	"testing"

	"mk/internal/diag"
	"mk/internal/driver"
	"mk/internal/source"
)

// r13MaxInput is the longest input the generator reads.
const r13MaxInput = 160

// r13SessionInputs bounds a session: under -fuzz each program keeps about a
// megabyte of it.
const r13SessionInputs = 1000

// r13Runs are the values of k each accepted program runs with.
var r13Runs = []uint64{0, 1, 4}

// r13Side is one form's verdict and outcomes.
type r13Side struct {
	codes []string // sorted, distinct; empty when accepted
	runs  []string // one per r13Runs, when the module was accepted
}

func (s r13Side) verdict() string {
	if len(s.codes) == 0 {
		return "accepted"
	}
	return strings.Join(s.codes, "+")
}

// r13Result is a judged program.
type r13Result struct {
	prog  *r13Program
	text  string
	sides []r13Side // by position in the modes asked for
	// broken says why the program could not be judged: a diagnostic that is
	// not a loan's or a move's, an internal error, a refused run.
	broken string
	report string
}

func (r *r13Result) accepted() bool {
	return !slices.ContainsFunc(r.sides, func(s r13Side) bool { return len(s.codes) > 0 })
}

// r13Session checks and runs units, on a session it replaces now and then:
// a session keeps what it checked for its lifetime.
type r13Session struct {
	mu   sync.Mutex
	s    *driver.CorpusSession
	used int
	n    int
}

func (r *r13Session) next(t testing.TB) (*driver.CorpusSession, string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.s == nil || r.used >= r13SessionInputs {
		s, err := driver.NewCorpusSession(driver.Config{})
		if err != nil {
			t.Fatal(err)
		}
		if s.Through() < diag.PhaseFlow {
			t.Fatalf("std is judged only through %s, so no loan is checked: %s", s.Through(), firstStdDiag(s))
		}
		r.s, r.used = s, 0
	}
	r.used++
	r.n++
	return r.s, fmt.Sprintf("r13/%d", r.n)
}

var r13Shared r13Session

// r13Judge checks p printed in modes and runs each when all are accepted.
func r13Judge(t testing.TB, p *r13Program, negative *r13Negative, modes ...r13Mode) *r13Result {
	t.Helper()
	res := &r13Result{prog: p, text: p.text(negative, modes...), sides: make([]r13Side, len(modes))}
	s, unit := r13Shared.next(t)
	out := s.CheckUnit(driver.UnitInput{Name: unit, Files: []driver.UnitFile{{Path: "r13.mk", Text: res.text}}})
	defer s.Forget([]string{unit})
	lines := strings.Split(res.text, "\n")
	starts := make([]int, len(modes))
	for i, m := range modes {
		starts[i] = slices.IndexFunc(lines, func(l string) bool { return strings.HasPrefix(l, r13ModeName[m]+"(") }) + 1
	}
	for _, e := range out.Report.Diags {
		d := e.Diag
		side := -1
		line := int(out.Sources.Position(d.At.StartPos()).Line)
		for i, at := range starts {
			if line >= at {
				side = i
			}
		}
		if side < 0 || d.Phase != diag.PhaseFlow {
			res.broken = d.Code.String() + " " + d.Message
			continue
		}
		if c := d.Code.String(); !slices.Contains(res.sides[side].codes, c) {
			res.sides[side].codes = append(res.sides[side].codes, c)
		}
	}
	for i := range res.sides {
		slices.Sort(res.sides[i].codes)
	}
	if len(out.Report.Diags) > 0 {
		res.report = out.Report.Text(out.Sources)
		return res
	}
	for i, m := range modes {
		for _, k := range r13Runs {
			r := s.RunUnit(driver.RunSpec{Unit: unit, Fn: "Run" + r13ModeName[m], Args: []uint64{k}, Tag: &driver.TagOptions{Seed: 1}})
			var o string
			switch e := r.Err; {
			case len(r.Violations) > 0:
				o = "violation " + violationText(&r.Violations[0], out.Sources)
			case r.Skipped != "":
				res.broken = "run skipped: " + r.Skipped
			case e == nil:
				o = fmt.Sprintf("value %d", int64(r.Value))
			case evalErrKinds[e.Kind] != "panic":
				res.broken = "run ended with " + evalErrKinds[e.Kind]
			default:
				o = fmt.Sprintf("panic %v %s", e.Panic, e.Message)
				if e.Panic.String() == "bounds" {
					o += "at " + r13Text(res.text, e.At, out)
				}
			}
			res.sides[i].runs = append(res.sides[i].runs, o)
		}
	}
	return res
}

// violated is the first memory violation of an accepted form.
func (r *r13Result) violated() string {
	for _, s := range r.sides {
		for _, o := range s.runs {
			if strings.HasPrefix(o, "violation") {
				return o
			}
		}
	}
	return ""
}

// signature says how the forms differ, "" when they do not.
func (r *r13Result) signature() string {
	if r.broken != "" {
		return "not judged: " + r.broken
	}
	if v := r.violated(); v != "" {
		return "memory " + v
	}
	a, b := r.sides[0], r.sides[1]
	if x, y := a.verdict(), b.verdict(); x != y {
		return "direct " + x + ", explicit " + y
	}
	for i := range a.runs {
		if x, y := a.runs[i], b.runs[i]; x != y {
			x, _, _ = strings.Cut(x, " ")
			y, _, _ = strings.Cut(y, " ")
			return "direct run ends in a " + x + ", explicit in another " + y
		}
	}
	return ""
}

// String shows both forms, both verdicts and both outcomes.
func (r *r13Result) String() string {
	var b strings.Builder
	fmt.Fprintf(&b, "%s\n", r.signature())
	for i, s := range r.sides {
		fmt.Fprintf(&b, "%s: %s; runs for k in %v: %q\n", r13ModeName[i], s.verdict(), r13Runs, s.runs)
	}
	_, body, _ := strings.Cut(r.text, r13Header)
	for _, item := range strings.Split(body, "\n\n") {
		if !strings.HasPrefix(strings.TrimLeft(item, "\n"), "Run") {
			b.WriteString(item + "\n")
		}
	}
	if r.report != "" {
		b.WriteString(r.report)
	}
	return b.String()
}

// r13Minimise shortens and zeroes data while the program keeps signature
// want, for at most budget programs.
func r13Minimise(data []byte, budget int, signature func([]byte) string, want string) []byte {
	same := func(d []byte) bool {
		if budget <= 0 {
			return false
		}
		budget--
		return signature(d) == want
	}
	for n := len(data) / 2; n > 0; n /= 2 {
		for len(data) >= n && same(data[:len(data)-n]) {
			data = data[:len(data)-n]
		}
	}
	for changed := true; changed && budget > 0; {
		changed = false
		for i := range data {
			if cut := slices.Delete(slices.Clone(data), i, i+1); same(cut) {
				data, changed = cut, true
				break
			}
			for _, v := range []byte{0, 1} {
				if data[i] <= v {
					continue
				}
				d := slices.Clone(data)
				if d[i] = v; same(d) {
					data, changed = d, true
					break
				}
			}
		}
	}
	return data
}

// r13Bytes is input i of a deterministic run from base.
func r13Bytes(base uint64, i int) []byte {
	x := splitmix{state: ProgramSeed(base, i)}
	data := make([]byte, 0, 96)
	for len(data) < cap(data) {
		for v, j := x.next(), 0; j < 8; j++ {
			data = append(data, byte(v>>(8*j)))
		}
	}
	return data
}

// r13Each runs do on inputs 0 to n-1 of base, some at a time.
func r13Each(n int, base uint64, do func(i int, data []byte)) {
	var wg sync.WaitGroup
	next := make(chan int)
	for range 4 {
		wg.Go(func() {
			for i := range next {
				do(i, r13Bytes(base, i))
			}
		})
	}
	for i := range n {
		next <- i
	}
	close(next)
	wg.Wait()
}

// r13Pending are the ways the two forms may still differ. The test counts
// the programs an entry matches instead of failing on them, and fails on an
// entry that matches none, which is to be removed. An empty list is the whole
// property.
var r13Pending = []struct {
	name  string
	match func(*r13Result) bool
}{
	// n = *r + 1 with r := &n: the write is checked while r's read, which
	// ended before it, still holds the loan.
	{"assignment that reads its target through a reference", func(r *r13Result) bool {
		return slices.Contains(r.sides[0].codes, "E0502") && r13Extra(r, "E0502", "E0503", "E0504") && slices.ContainsFunc(r.prog.calls, func(c r13Call) bool { return c.form == "assign" })
	}},
	// Sum(*r, n) with r := mut n, and F(s[0], xs) that moves xs: both are
	// checked while r's read, which ended before them, still holds the loan.
	{"plain read or move after a read through a reference", func(r *r13Result) bool {
		return r13Extra(r, "E0503", "E0504") && slices.ContainsFunc(r.prog.calls, func(c r13Call) bool { return c.node.thenPlain() })
	}},
}

// r13Extra reports whether the direct form draws every code the explicit one
// draws, and more, all of them among codes.
func r13Extra(r *r13Result, codes ...string) bool {
	if r.broken != "" {
		return false
	}
	a, b := r.sides[0].codes, r.sides[1].codes
	for _, c := range a {
		if !slices.Contains(b, c) && !slices.Contains(codes, c) {
			return false
		}
	}
	return len(a) > len(b) && !slices.ContainsFunc(b, func(c string) bool { return !slices.Contains(a, c) })
}

// r13IsPending is the index of the first entry of r13Pending r matches, -1
// for none.
func r13IsPending(r *r13Result) int {
	for i, p := range r13Pending {
		if p.match(r) {
			return i
		}
	}
	return -1
}

func r13Pair(t testing.TB, data []byte) *r13Result {
	return r13Judge(t, r13Make(data[:min(len(data), r13MaxInput)]), nil, r13Direct, r13Explicit)
}

// TestR13_DirectMatchesExplicit is the property on generated programs.
func TestR13_DirectMatchesExplicit(t *testing.T) {
	t.Parallel()
	n := 6000
	if testing.Short() {
		n = 1200
	}
	type found struct {
		n    int
		at   int
		data []byte
	}
	var mu sync.Mutex
	var accepted, rejected, runs, alias, panics, early int
	pending := make([]int, len(r13Pending))
	classes, codes, bad := map[string]int{}, map[string]int{}, map[string]*found{}
	r13Each(n, 0x5231_33, func(i int, data []byte) {
		r := r13Pair(t, data)
		mu.Lock()
		defer mu.Unlock()
		for c := range r.prog.class {
			classes[c]++
		}
		if i := r13IsPending(r); i >= 0 {
			pending[i]++
			return
		}
		if sig := r.signature(); sig != "" {
			if f := bad[sig]; f == nil {
				bad[sig] = &found{1, i, data}
			} else if f.n++; i < f.at {
				f.at, f.data = i, data
			}
			return
		}
		if !r.accepted() {
			rejected++
			codes[r.sides[0].verdict()]++
			return
		}
		accepted++
		if r.prog.alias {
			alias++
		}
		for _, o := range r.sides[0].runs {
			runs++
			if strings.HasPrefix(o, "panic") {
				panics++
			}
		}
		if r.prog.class["try"] || r.prog.class["fallible-callee"] {
			early++
		}
	})
	t.Logf("%d programs: %d accepted in both forms (%d read what the call borrows, %d can leave early), %d rejected in both with one code set (%s); %d runs of each form, %d of them panics",
		n, accepted, alias, early, rejected, codeTable(codes), runs, panics)
	t.Logf("constructs: %s", codeTable(classes))
	for i, p := range r13Pending {
		t.Logf("pending: %d programs, %s", pending[i], p.name)
		if pending[i] == 0 && !testing.Short() { // a short run is too few to say so
			t.Errorf("no program differs as r13Pending says, %s: remove the entry", p.name)
		}
	}
	// Every signature fails the test. The first few are shown minimised, those
	// where one form is accepted before those that differ in a further code.
	sigs := sortedKeys(bad)
	slices.SortStableFunc(sigs, func(x, y string) int {
		return r13Bit(!strings.Contains(x, "accepted")) - r13Bit(!strings.Contains(y, "accepted"))
	})
	for i, sig := range sigs {
		f := bad[sig]
		if i >= 6 {
			t.Errorf("%d programs, first %d: %s", f.n, f.at, sig)
			continue
		}
		data := r13Minimise(f.data, 400, func(d []byte) string {
			r := r13Pair(t, d)
			if r13IsPending(r) >= 0 {
				return "pending"
			}
			return r.signature()
		}, sig)
		t.Errorf("%d programs, first %d: %v", f.n, f.at, r13Pair(t, data))
	}
	for _, c := range []struct {
		what      string
		got, want int
	}{
		{"accepted in both forms", accepted, n / 4},
		{"rejected in both forms", rejected, n / 20},
		{"accepted with a value that reads what the call borrows", alias, n / 20},
		{"accepted that can leave early", early, n / 20},
		{"runs that panic", panics, n / 20},
		{"rejected with E0501", codes["E0501"], n / 100},
		{"rejected with E0504", codes["E0504"], n / 200},
	} {
		if c.got < c.want {
			t.Errorf("%d programs %s; want at least %d of %d", c.got, c.what, c.want, n)
		}
	}
	for _, c := range r13Constructs {
		if classes[c] < n/400 {
			t.Errorf("construct %s in %d of %d programs; want at least %d", c, classes[c], n, n/400)
		}
	}
}

// r13Constructs are the marks every run must draw.
var r13Constructs = []string{
	"array", "nested-array", "nested-field", "array-struct", "list", "list-struct", "container",
	"through-ref", "through-slice", "slice-in-record", "ref-to-ref", "array-to-slice",
	"index-effect", "index-computed", "borrow-index-effect", "receiver-index-effect",
	"effect", "try", "else", "panic-operand", "binary", "if-operand", "nested-call", "nested-constructor",
	"nested-read", "method-read", "method-operand", "generic-operand", "fn-value-operand",
	"ref-value", "ref-result", "mut-result", "slice-value", "capture", "capture-mut",
	"local-&int", "local-mut int", "local-&&int", "local-mut mut int", "local-[]int", "local-mut []int",
	"local-HS", "local-HM", "local-&P", "local-mut P", "later-use",
	"form-call", "form-method", "form-list-method", "form-slice-method", "form-constructor", "form-record",
	"form-generic", "form-generic-explicit", "form-fn-value", "form-const-fn", "form-value-method",
	"form-container-method", "form-enum", "form-array", "form-assign", "compound-assign", "condition",
	"moved-holder", "holder-result", "moved-ref", "lent-ref", "fields-reordered", "result-mut", "result-ref", "fallible-callee",
	"loop", "while", "branch",
}

// TestR13_LaterUseIsRejected: a reference taken before a call that borrows
// its place the other way, and used after it, is rejected by R5 in both
// forms, with one code set.
func TestR13_LaterUseIsRejected(t *testing.T) {
	t.Parallel()
	n := 1500
	if testing.Short() {
		n = 300
	}
	var mu sync.Mutex
	tried, wrong := 0, 0
	codes := map[string]int{}
	r13Each(n, 0x6e6567, func(i int, data []byte) {
		r := r13Pair(t, data)
		if r.broken != "" || !r.accepted() {
			return
		}
		for _, neg := range r.prog.negatives() {
			q := r13Judge(t, r.prog, &neg, r13Direct, r13Explicit)
			mu.Lock()
			tried++
			codes[q.sides[1].verdict()]++
			if q.signature() != "" || len(q.sides[0].codes) == 0 {
				if wrong++; wrong <= 3 {
					t.Errorf("program %d with %q and %q: %v", i, neg.take, neg.use, q)
				}
			}
			mu.Unlock()
		}
	})
	t.Logf("%d later uses, %d wrong; explicit verdicts: %s", tried, wrong, codeTable(codes))
	if tried < n/4 {
		t.Errorf("only %d later uses from %d programs", tried, n)
	}
}

// TestR13_WrongOrderIsSeen: naming the values right to left changes some
// results, and naming the borrows before later values rejects some accepted
// programs, so the comparison can see either mistake.
func TestR13_WrongOrderIsSeen(t *testing.T) {
	t.Parallel()
	const n = 1000
	var mu sync.Mutex
	order, early := 0, 0
	r13Each(n, 0x77726f6e67, func(i int, data []byte) {
		p := r13Make(data)
		a := r13Judge(t, p, nil, r13Explicit, r13Reversed)
		b := r13Judge(t, p, nil, r13Explicit, r13BorrowFirst)
		mu.Lock()
		defer mu.Unlock()
		if a.broken == "" && a.accepted() && a.signature() != "" {
			order++
		}
		if b.broken == "" && len(b.sides[0].codes) == 0 && len(b.sides[1].codes) > 0 {
			early++
		}
	})
	t.Logf("of %d programs, %d end differently with the values reversed, %d are rejected with the borrows first", n, order, early)
	if order < n/80 || early < n/80 {
		t.Errorf("values reversed seen in %d programs, borrows first in %d; want at least %d of each", order, early, n/80)
	}
}

// FuzzR13DirectMatchesExplicit is the property on fuzzed choices.
func FuzzR13DirectMatchesExplicit(f *testing.F) {
	f.Add([]byte{})
	for i := range 8 {
		f.Add(r13Bytes(0x66757a7a, i))
	}
	f.Fuzz(func(t *testing.T, data []byte) {
		if r := r13Pair(t, data); r.signature() != "" && r13IsPending(r) < 0 {
			t.Error(r)
		}
	})
}

// r13Text is the source text at a span up to its first operand, which says
// whose bounds check failed in both forms, whose lines and operands differ.
// A span in std is its file and line.
func r13Text(text string, at source.Span, out driver.UnitOutcome) string {
	pos := out.Sources.Position(at.StartPos())
	if !strings.HasSuffix(pos.Path, "/r13.mk") {
		return fmt.Sprintf("%s:%d", pos.Path, pos.Line)
	}
	head, _, _ := strings.Cut(text[at.Start:at.End], "(")
	return head
}
