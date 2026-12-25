// Why: mk fix must apply only fixes it has proven, yet one fix often
// uncovers the next; the loop has to reach a fixed point across the module
// and report the whole chain.
//
// What: Session.Fix with FixOptions, FixRound and FixResult;
// the progress tests passedManifest and clauseMovedUp; provenFixes;
// and the short-form round (shortForms, printShaped, shortFormEdit).
//
// How: candidates are applied to an in-memory overlay and the package is
// recompiled; a set is kept only when the recompile shows progress, so
// nothing unverified is written (fix_round.go). A rename must also have moved a declaration
// and all its uses together (fix_rename.go). A compiles or alternatives fix is offered,
// never applied.

package driver

import (
	"io"
	"os"
	"sort"
	"strings"

	"mk/internal/ast"
	"mk/internal/diag"
	"mk/internal/fmtspec"
	"mk/internal/mir"
	"mk/internal/source"
	"mk/internal/syntax"
	"mk/internal/types"
)

// FixOptions are mk fix's.
type FixOptions struct {
	// DryRun computes the chain and writes nothing.
	DryRun bool
	// MaxRounds bounds the loop; 0 means 20 rounds that do not lower the
	// number of errors, and any number that do.
	MaxRounds int
	// Canonical runs the canonical rounds of doc/style.md
	// (canonical.go) once the package checks clean.
	Canonical bool
	// Mk raises the `mk` of the package's pkg.mk to this version before the
	// canonical rounds, which write only forms that `mk` reads; "" leaves it.
	Mk string
	// Progress, when set, gets a line per recheck of the canonical rounds.
	Progress io.Writer
}

// FixRound is one round of the chain: the phase it started from, how many
// diagnostics that phase had, and the fixes it applied.
type FixRound struct {
	Phase   string
	Diags   int
	Applied []AppliedFix
}

// FixResult is mk fix's outcome.
type FixResult struct {
	Rounds []FixRound
	// Final is the last check: what is left, with its offered fixes.
	Final Result
	// Files are the package files the chain changed, OS paths, sorted.
	Files []string
	// Held are the canonical rounds the package's `mk` is too old for.
	Held []HeldRound
	// Stopped says why the loop ended: clean, no proven fix, no progress,
	// or the round bound.
	Stopped string
	// checks counts the recompilations of the chain's rounds.
	checks int
}

// Fix runs mk fix over the session's root. The session's own Config is
// used for every round, with an overlay of the edited files; files are
// written once at the end (with LF line ends), all of them or none, unless
// DryRun.
func (s *Session) Fix(opt FixOptions) (*FixResult, error) {
	maxRounds := opt.MaxRounds
	if maxRounds <= 0 {
		maxRounds = 20
	}
	if s.cfg.StdTests != "" && s.cfg.StdDir == "" {
		// std is the subject, so its files are edited where MK_STD names
		// them; the embedded std cannot be.
		return nil, usagef("mk fix --std edits std's own files: set MK_STD to the std directory")
	}
	ov := &overlay{files: map[string]string{}, base: s.cfg.ReadFile}
	cfg := s.cfg
	cfg.ReadFile = ov.read
	cfg.GenView = false
	cfg.MaxDiags = diag.NoCap // progress counts every diagnostic, not the text cap's 50
	// The rounds read only the subject's own syntax and typed bodies (pkgB,
	// or the --std selection); dependency packages and unselected std modules
	// stay cache-eligible and release their front-end memory immediately.
	cfg.ReleaseFront = true
	cfg.KeepSyntax = false
	cfg.KeepSyntaxFor = nil
	cfg.keepSubjectSyntax = true
	if cfg.StdTests == "" {
		cfg.LazyStd = true
	}
	probeCfg := cfg
	probeCfg.keepSubjectSyntax = false
	out := &FixResult{}
	check := func() (Result, *Session, error) {
		out.checks++
		ns, err := NewSession(cfg)
		if err != nil {
			return Result{}, nil, err
		}
		r := ns.Check()
		if ns.w != nil {
			// Check already drained front-cache writes; drop the in-memory
			// bundle/summary tables so the retained Session stays lean.
			ns.w.front = nil
		}
		return r, ns, nil
	}
	probe := func() (Result, error) {
		ns, err := NewSession(probeCfg)
		if err != nil {
			return Result{}, err
		}
		return ns.Check(), nil
	}
	hashRound, hashFiles, hashNotes, err := s.fixArchiveHashes(opt.DryRun) // pkg.sum (fix_pkgsum.go)
	if err != nil {
		return nil, err
	}
	res, cur, err := check()
	if err != nil {
		return nil, err
	}
	if hashRound != nil {
		out.Rounds = append(out.Rounds, *hashRound)
	}
	changed := map[string]bool{}
	renamed := map[string][]string{"become": {"become_"}} // the names the chain changed, old to new
	becomeBegun := false
	// Rounds that leave fewer errors or reach a later phase end by themselves.
	// Only the others, which move an error to a caller, count to the bound:
	// a chain cut short would leave work for a second run.
	bounded := 0
	for {
		if len(res.Report.Diags) == 0 {
			out.Stopped = "clean"
			break
		}
		if bounded == maxRounds {
			out.Stopped = "round bound"
			break
		}
		// A clause fix is written only when mk check would label it
		// proven: its callers' errors, followed, must end in progress.
		cur.verifyFixes(res, ov, cfg, &res, maxVerify, true)
		cands := s.becomeFixes(res, ov, becomeBegun) // fix_become.go
		cands = append(cands, s.provenFixes(res, ov)...)
		cands = append(cands, s.holeFixes(res, ov, renamed)...) // fix_become.go
		// Once std has removed fs.Info's 1.1 fields, their reads are
		// E0203; their rewrite is proven by this loop's recompile.
		for _, c := range cur.fsInfoFixes(res, ov) {
			if c.d != nil {
				cands = append(cands, c) // while the fields exist, the clean round below rewrites them
			}
		}
		cands = append(cands, cur.stackSizeFixes(res, ov)...) // fix_become.go
		cands = append(cands, s.hasFlowsFixes(res, ov)...)    // fix_hasflows.go
		if opt.Canonical {
			// The release round rewrites 1.0 code's E0701s
			// (canonical_release.go), proven by this loop's recompile.
			cands = append(cands, cur.releaseFixes(res, ov)...)
		}
		if len(cands) == 0 {
			out.Stopped = "no proven fix"
			break
		}
		fr := FixRound{Phase: res.Report.Phase.String(), Diags: len(res.Report.Diags)}
		// A release-round candidate (canonical_release.go) is tried alone,
		// after the others, and kept only by releaseKept.
		var together, release []fixCand
		for _, c := range cands {
			if releaseOnly([]fixCand{c}) {
				release = append(release, c)
			} else {
				together = append(together, c)
			}
		}
		t := &fixTrial{s: s, ov: ov, check: check, text: ov.snapshot(), names: cur.namesOf(res, ov), res: res, best: res, left: maxTrials}
		if err := t.run(together); err != nil {
			return nil, err
		}
		for _, c := range release {
			if t.cur != nil {
				break
			}
			ov.apply([]fixCand{c})
			nres, ns, err := check()
			if err != nil {
				return nil, err
			}
			if s.releaseKept(c, nres, ov) && better(nres.Report, res.Report) {
				t.kept, t.best, t.cur, fr.Phase = []fixCand{c}, nres, ns, releasePhase
				break
			}
			ov.restore(t.text)
		}
		if t.cur == nil {
			refuseFixes(cands)
			out.Stopped = "no progress"
			break
		}
		for _, c := range t.inOrder(cands) {
			fr.Applied = append(fr.Applied, c.applied)
			for i := range c.edits {
				changed[c.pathOf(i)] = true
			}
			c.recordRenames(res, renamed)
			becomeBegun = becomeBegun || c.applied.Why == becomeWhy
		}
		if !better(t.best.Report, res.Report) || opt.MaxRounds > 0 {
			bounded++
		}
		res, cur = t.best, t.cur
		out.Rounds = append(out.Rounds, fr)
	}
	if out.Stopped == "clean" {
		// While std still has fs.Info's 1.1 fields beside the new:
		// the reads are rewritten, kept when the package still checks clean.
		if cands := cur.fsInfoFixes(res, ov); len(cands) > 0 {
			cur, res = nil, Result{}
			kept, nres, ns, err := applyProven(cands, ov, check, probe)
			if err != nil {
				return nil, err
			}
			if len(kept) > 0 {
				fr := FixRound{Phase: fsInfoPhase}
				sortCands(kept)
				for _, c := range kept {
					fr.Applied = append(fr.Applied, c.applied)
					changed[c.path] = true
				}
				out.Rounds = append(out.Rounds, fr)
				res, cur = nres, ns
			} else {
				res, cur, err = check()
				if err != nil {
					return nil, err
				}
			}
		}
		if opt.Canonical {
			// The rounds, the short form below and the layout of mk fmt
			// (canonical_run.go).
			r := &canonicalRun{s: s, cur: cur, res: res, ov: ov, check: check, changed: map[string]bool{}, progress: opt.Progress, refused: map[string]bool{}}
			rounds, held, notes, err := r.upgrade(opt.Mk)
			if err != nil {
				return nil, err
			}
			cur, res = r.cur, r.res
			out.Rounds, out.Held = append(out.Rounds, rounds...), held
			hashNotes = append(hashNotes, notes...)
			for p := range r.changed {
				changed[p] = true
			}
		} else if cands := cur.shortForms(res, ov); len(cands) > 0 {
			// A clean package's calls of a Print-shaped callee lose a
			// written () when the text has no hole, kept only when the result
			// still checks clean. All the edits are rechecked together and kept
			// or dropped together: each is proven by the same rule, so a failed
			// recheck means a rule bug, not one bad edit to single out.
			cur = nil
			saved := ov.snapshot()
			ov.apply(cands)
			nres, err := probe()
			if err != nil {
				return nil, err
			}
			if len(nres.Report.Diags) == 0 {
				fr := FixRound{Phase: "short form"}
				for _, c := range cands {
					fr.Applied = append(fr.Applied, c.applied)
					changed[c.path] = true
				}
				out.Rounds = append(out.Rounds, fr)
				res = nres
			} else {
				ov.restore(saved)
			}
		}
	}
	// What is left is offered with its compiles fixes recompiled.
	if cur != nil {
		cur.verifyCompiles(res, ov, cfg, &res)
	}
	out.Final = res
	out.Final.Notes = append(out.Final.Notes, hashNotes...)
	for p := range changed {
		out.Files = append(out.Files, p)
	}
	sort.Strings(out.Files)
	if !opt.DryRun {
		var files []newText
		for _, p := range out.Files {
			files = append(files, newText{p, ov.files[p]})
		}
		if err := writeTogether(files, os.Rename); err != nil { // fix_write.go
			if len(hashFiles) > 0 {
				err = usagef("the pkg-sum round wrote %s, but then: %v", strings.Join(hashFiles, " and "), err)
			}
			out.Files = hashFiles
			return out, err
		}
	}
	out.Files = append(out.Files, hashFiles...) // written by the pkg-sum round itself
	sort.Strings(out.Files)
	return out, nil
}

// passedManifest is progress for a manifest fix: the manifest step failed
// before the set, and after it either passes, so the package's own stages
// run for the first time, or still fails but no longer at any diagnostic the
// set fixed and with no more diagnostics, as when a dependency's manifest is
// the next to need the same fix. The package's diagnostics are not
// comparable with the manifest's (the step reports alone), so a 1.1 manifest
// of a package with errors of its own is still fixed. An edit that makes the
// compiler fail is never progress.
func passedManifest(set []fixCand, after, before Result) bool {
	if before.Reached != StageManifest || internalCount(after.Report) > internalCount(before.Report) {
		return false
	}
	if after.Reached > StageManifest {
		return true
	}
	if len(after.Report.Diags) > len(before.Report.Diags) {
		return false
	}
	for _, e := range after.Report.Diags {
		sf := after.Sources.File(e.Diag.At.File)
		if sf == nil {
			continue
		}
		l, col := lineColOf(sf.Text, e.Diag.At.Start)
		at := sf.Path + ":" + itoaQ(l) + ":" + itoaQ(col)
		for _, c := range set {
			if c.applied.At == at {
				return false
			}
		}
	}
	return true
}

// clauseMovedUp is the progress rule for a flow clause: a set of one `into`
// or `from` clause fix (E0604, E0602) whose error moved to a caller, the
// next round's to fix. A clause is only ever added, so the loop cannot
// cycle; maxRounds bounds a long call chain.
func clauseMovedUp(set []fixCand, after, before Result) bool {
	if len(set) != 1 || set[0].d == nil {
		return false
	}
	if c := set[0].d.Code; c != diag.E0604 && c != diag.E0602 {
		return false
	}
	return internalCount(after.Report) == 0 && movedUp(after, before, set[0].d)
}

// provenFixes are the report's proven fixes whose edits all lie in package
// files the session read (never std, never a generated file).
func (s *Session) provenFixes(res Result, ov *overlay) []fixCand {
	var out []fixCand
	for _, e := range res.Report.Diags {
		d := e.Diag
		for _, f := range d.Fixes {
			if f.Class != diag.Proven || len(f.Edits) == 0 { // never compiles or alternatives
				continue
			}
			paths := make([]string, len(f.Edits))
			ok, one := true, true
			for i, ed := range f.Edits {
				paths[i] = s.osPath(res.Sources, ed.Span.File, ov)
				ok = ok && paths[i] != ""
				one = one && paths[i] == paths[0]
			}
			if !ok {
				continue
			}
			path := paths[0]
			if one {
				paths = nil
			}
			at := ""
			if sf := res.Sources.File(d.At.File); sf != nil {
				l, c := lineColOf(sf.Text, d.At.Start)
				at = sf.Path + ":" + itoaQ(l) + ":" + itoaQ(c)
			}
			out = append(out, fixCand{path: path, paths: paths, edits: f.Edits, applied: AppliedFix{Code: d.Code, At: at, Why: f.Why}, d: d})
		}
	}
	return out
}

func lineColOf(text string, off uint32) (int, int) {
	off = min(off, uint32(len(text)))
	before := text[:off]
	return strings.Count(before, "\n") + 1, int(off) - strings.LastIndexByte(before, '\n')
}

// shortForms is the short form (no empty record) as mk fix writes it (no
// diagnostic, so its AppliedFix has no code): every call
// in a package body of a callee of the Print shape (its last two parameters
// a const str and a type parameter bounded by Fields[Format], after the
// receiver), of the runners lower expands Print and Arena.Fmt into, and of
// Writer.Str, the one call of a straight-line Print with no hole, whose
// last argument is a written () after a string literal with no hole
// loses ", ()". The callee's signature is known only here, after check;
// mk fmt, which sees tokens, rewrites only a bare Print. A call whose text
// holds a comment, or anything but one string literal before the (), is
// left as written.
func (s *Session) shortForms(res Result, ov *overlay) []fixCand {
	if s == nil || s.w == nil || s.w.sem5 == nil {
		return nil
	}
	k := s.w.sem5.known
	// An unpadded Print is lowered straight-line (internal/lower/format.go):
	// one with no hole and a non-empty text is one Writer.Str call at the
	// Print call's span. shortFormEdit judges the text, so a Writer.Str call
	// the user wrote, which never ends in a str literal and (), is left.
	str := types.NoItem
	if k.FmtRun != types.NoItem {
		key := s.w.items.Get(k.FmtRun).Key.String()
		if dot := strings.LastIndexByte(key, '.'); dot >= 0 {
			if id, ok := s.w.items.ByKey(types.MemberKey(key[:dot], "Writer", "Str")); ok {
				str = id
			}
		}
	}
	seen := map[source.Span]bool{}
	var out []fixCand
	for _, m := range s.subjectMods() {
		if m.mod == nil {
			continue
		}
		for _, id := range m.mod.Items {
			switch s.w.items.Get(id).Kind {
			case types.KindFunc, types.KindLiteral, types.KindTest:
			default:
				continue
			}
			e := s.w.sem5.body(id)
			if e == nil || e.mir == nil {
				continue
			}
			b := e.mir
			for _, bl := range b.Blocks {
				t := bl.Term
				if t.Kind != mir.TermCall && t.Kind != mir.TermTailCall || t.Callee.Kind != mir.CallDirect || int(t.Span) >= len(b.Spans) {
					continue
				}
				fn := t.Callee.Fn.Item
				if fn != k.FmtRun && fn != k.FmtArena && (fn != str || str == types.NoItem) && !s.printShaped(fn, k.Format) {
					continue
				}
				sp := b.Spans[t.Span]
				if seen[sp] {
					continue
				}
				seen[sp] = true
				path := s.osPath(res.Sources, sp.File, ov)
				if path == "" {
					continue
				}
				ov.mu.Lock()
				text := ov.files[path]
				ov.mu.Unlock()
				ed, ok := shortFormEdit(sp, text)
				if !ok {
					continue
				}
				at := ""
				if sf := res.Sources.File(sp.File); sf != nil {
					l, c := lineColOf(sf.Text, sp.Start)
					at = sf.Path + ":" + itoaQ(l) + ":" + itoaQ(c)
				}
				out = append(out, fixCand{path: path, edits: []diag.Edit{ed},
					applied: AppliedFix{At: at, Why: "the text has no hole: the record () is left out"}})
			}
		}
	}
	// In source order, file by file, whatever order the bodies came in.
	sort.SliceStable(out, func(i, j int) bool {
		if out[i].path != out[j].path {
			return out[i].path < out[j].path
		}
		return out[i].edits[0].Span.Start < out[j].edits[0].Span.Start
	})
	return out
}

// printShaped reports whether fn's signature is of the Print shape
// (check's formatShaped).
func (s *Session) printShaped(fn types.ItemID, format types.ItemID) bool {
	if fn == types.NoItem || format == types.NoItem {
		return false
	}
	fd, ok := s.w.items.Get(fn).Decl.(*types.FuncDecl)
	if !ok {
		return false
	}
	ps := fd.Sig.Params
	if fd.Sig.Receiver != types.NoReceiver && len(ps) > 0 {
		ps = ps[1:]
	}
	if len(ps) < 2 {
		return false
	}
	f, a := ps[len(ps)-2], ps[len(ps)-1]
	ty := s.w.tab.Get(a.Type)
	if !f.Const || f.Type != types.Str || a.Const || ty.Kind != types.KParam || int(ty.Index) >= len(fd.Sig.Generics) {
		return false
	}
	for _, b := range fd.Sig.Generics[ty.Index].Bounds {
		if b.Kind == types.BoundFields && b.Inner == types.BoundInterface && b.Item == format {
			return true
		}
	}
	return false
}

// shortFormEdit is the edit that removes ", ()" from the call at sp in
// text: its argument list is the last bracket group, its last argument is
// () and the one before it a single string literal whose text has no hole
// and no scan problem. False for anything else, and for a call that holds a
// comment.
func shortFormEdit(sp source.Span, text string) (diag.Edit, bool) {
	if sp.End > uint32(len(text)) || sp.Start >= sp.End {
		return diag.Edit{}, false
	}
	toks, ds := syntax.Lex(sp.File, text[sp.Start:sp.End])
	if len(ds) > 0 {
		return diag.Edit{}, false
	}
	var ts []ast.Token
	for _, t := range toks {
		switch t.Kind {
		case ast.TokWhitespace, ast.TokNewline, ast.TokTerm, ast.TokEOF:
			continue
		case ast.TokComment, ast.TokDocComment:
			return diag.Edit{}, false
		}
		ts = append(ts, t)
	}
	n := len(ts)
	// ... , "text" , ( ) )
	if n < 6 || ts[n-1].Kind != ast.TokRParen || ts[n-2].Kind != ast.TokRParen || ts[n-3].Kind != ast.TokLParen ||
		ts[n-4].Kind != ast.TokComma || (ts[n-6].Kind != ast.TokComma && ts[n-6].Kind != ast.TokLParen) {
		return diag.Edit{}, false
	}
	// Between the comma or ( at n-6 and the last ) every bracket is
	// balanced, so the record is the last argument of the call's own list.
	lit := ts[n-5]
	src := text[sp.Start+lit.Start : sp.Start+lit.End()]
	switch lit.Kind {
	case ast.TokStr, ast.TokRawStr, ast.TokMultiStr:
	default:
		return diag.Edit{}, false
	}
	val, ok := syntax.StringValue(lit.Kind, src)
	if !ok {
		return diag.Edit{}, false
	}
	if holes, _, problem := fmtspec.Scan(val); len(holes) > 0 || problem != "" {
		return diag.Edit{}, false
	}
	return diag.Edit{Span: source.Span{File: sp.File, Start: sp.Start + lit.End(), End: sp.Start + ts[n-1].Start}}, true
}
