// Why: one command has to upgrade a package: raise its `mk` when asked, write
// the short forms that release reads, lay the files out, and break none of the
// targets the package is built for.
//
// What: canonicalRun.upgrade, the canonical stage of Session.Fix; the rounds
// `mk version` (raise) and `format` (layout); HeldRound with HeldText;
// proveTargets, which checks the result under the other targets; and
// FixTargets, the targets `mk fix --all-targets` runs for.
//
// How: the rounds, the short form and the layout repeat until a turn changes
// nothing, since a form that a line was too long for may fit once the line is
// laid out again. All of it happens in the overlay. At the end the package is
// checked under every other target its manifest (std's, for --std) selects
// modules for: the rounds judge types under one target, and a shared file may
// name a type that is another one elsewhere. A file with an error there gets
// the text it had before the stage. A target the package did not check clean
// under before proves nothing, and is named in a note.

package driver

import (
	"path/filepath"
	"slices"
	"strings"

	"mk/internal/ast"
	"mk/internal/diag"
	"mk/internal/format"
	"mk/internal/syntax"
	"mk/internal/types"
)

const (
	layoutPhase = "format"
	raisePhase  = "mk version"
	// maxUpgradeTurns bounds the turns of rounds and layout.
	maxUpgradeTurns = 4
)

// HeldRound is a canonical round whose form the package's `mk` is too old
// for: what it would rewrite, and the `mk` it needs.
type HeldRound struct {
	Phase  string `json:"phase"`
	Needs  string `json:"needs"`
	Places int    `json:"places"`
}

// HeldText is the one line that says which rounds were held back.
func HeldText(held []HeldRound) string {
	var parts []string
	needs := format.Version{}
	for _, h := range held {
		noun := " place"
		if h.Phase == layoutPhase {
			noun = " file"
		}
		if h.Places != 1 {
			noun += "s"
		}
		parts = append(parts, h.Phase+" ("+itoaQ(h.Places)+noun+")")
		if v, ok := readVersion(h.Needs); ok && v.AtLeast(needs) {
			needs = v
		}
	}
	return "held back, the package's `mk` is too old: " + strings.Join(parts, ", ") +
		"; `mk fix --canonical --mk " + needs.String() + "` raises `mk` in pkg.mk and writes them"
}

// readVersion reads the text of a version, "0.16"; false for any other.
func readVersion(s string) (format.Version, bool) {
	v := format.ManifestVersion(`const Package = pkg.Package(mk: ` + mkQuote(s) + `)`)
	return v, s != "" && v != format.Oldest
}

// versionOf is the language version of the package's text: its manifest's
// `mk`, or the newest. std and a package without a manifest are the newest.
func (r *canonicalRun) versionOf() format.Version {
	if r.s.cfg.StdTests != "" {
		return format.Newest
	}
	if p := r.manifest(); p != "" {
		return format.ManifestVersion(r.ov.files[p])
	}
	return format.VersionFor(filepath.Join(r.s.root.dir, "x.mk"))
}

// manifest is the package's pkg.mk when the session read one, or "".
func (r *canonicalRun) manifest() string {
	p := filepath.Clean(filepath.Join(r.s.root.dir, "pkg.mk"))
	if r.s.cfg.StdTests != "" || r.s.root.kind != rootPackage || !r.ov.wasRead(p) {
		return ""
	}
	return p
}

// upgrade runs the canonical stage. to is the `mk` to raise the package to, or
// "". It returns the rounds that changed something.
func (r *canonicalRun) upgrade(to string) (rounds []FixRound, held []HeldRound, notes []string, err error) {
	if err := r.clean(); err != nil {
		return nil, nil, nil, err
	}
	before := r.ov.snapshot()
	r.version = r.versionOf()
	if to != "" {
		fr, err := r.raise(to)
		if err != nil {
			return nil, nil, nil, err
		}
		if fr != nil {
			rounds = append(rounds, *fr)
		}
	}
	for turn := 0; turn < maxUpgradeTurns; turn++ {
		done, err := r.rounds()
		if err != nil {
			return nil, nil, nil, err
		}
		short, err := r.short()
		if err != nil {
			return nil, nil, nil, err
		}
		laid, err := r.layout()
		if err != nil {
			return nil, nil, nil, err
		}
		done = append(append(done, short...), laid...)
		if len(done) == 0 {
			break
		}
		rounds = append(rounds, done...)
		if len(laid) == 0 {
			break // the rounds ran to their own end
		}
	}
	if held, err = r.held(); err != nil {
		return nil, nil, nil, err
	}
	rounds, notes, err = r.proveTargets(rounds, before)
	return rounds, held, notes, err
}

// raise writes `mk: "to"` over the manifest's own. nil when the manifest names
// that version already.
func (r *canonicalRun) raise(to string) (*FixRound, error) {
	want, ok := readVersion(to)
	if !ok {
		return nil, usagef("--mk %s: not a version, such as %s", to, format.Newest)
	}
	p := r.manifest()
	if p == "" {
		return nil, usagef("--mk raises the `mk` of a package's pkg.mk, and there is none here")
	}
	if !format.Newest.AtLeast(want) {
		return nil, usagef("--mk %s: this mk writes the forms of releases up to %s", to, format.Newest)
	}
	e := &manifestEditor{path: p, text: r.ov.files[p]}
	if err := e.parse(); err != nil {
		return nil, usagef("%v", err)
	}
	a := e.arg("mk")
	var lit *ast.BasicLit
	if a != nil {
		lit, _ = a.Value.(*ast.BasicLit)
	}
	if lit == nil || lit.Kind != ast.TokStr || lit.Raw == `""` {
		return nil, usagef("%s names no `mk`, so nothing is held back and there is nothing to raise", p)
	}
	was, ok := syntax.StringValue(lit.Kind, lit.Raw)
	if have, good := readVersion(string(was)); !ok || !good {
		return nil, usagef("%s: `mk: %s` is not a version", p, lit.Raw)
	} else if have == want {
		return nil, nil
	} else if have.AtLeast(want) {
		return nil, usagef("--mk %s is older than %s, which %s names; mk fix only raises it", to, string(was), p)
	}
	l, c := lineColOf(e.text, lit.Span().Start)
	cand := fixCand{path: p, edits: []diag.Edit{{Span: lit.Span(), Text: mkQuote(want.String())}},
		applied: AppliedFix{At: r.s.root.prefix + "pkg.mk:" + itoaQ(l) + ":" + itoaQ(c),
			Why: "the package needs mk " + want.String() + " from now on, was " + string(was)}}
	kept, err := r.prove([]fixCand{cand}, false)
	if err != nil {
		return nil, err
	}
	if len(kept) == 0 {
		return nil, usagef("%s does not check with `mk: \"%s\"`", p, want)
	}
	r.version = want
	fr := &FixRound{Phase: raisePhase}
	r.keep(fr, kept)
	return fr, r.clean()
}

// short is the short form round: a call of a Print-shaped callee loses a
// written ().
func (r *canonicalRun) short() ([]FixRound, error) {
	return r.one("short form", r.cur.shortForms(r.res, r.ov))
}

// one proves cands as a round of their own.
func (r *canonicalRun) one(phase string, cands []fixCand) ([]FixRound, error) {
	if cands = r.fresh(cands); len(cands) == 0 {
		return nil, nil
	}
	r.say("%s: %d places", phase, len(cands))
	kept, err := r.prove(cands, false)
	if err != nil {
		return nil, err
	}
	if err := r.clean(); err != nil || len(kept) == 0 {
		return nil, err
	}
	fr := FixRound{Phase: phase}
	r.keep(&fr, kept)
	return []FixRound{fr}, nil
}

// layout is mk fmt over the subject's files and its manifest, each file one
// candidate, for the version the overlay's manifest names (--mk may just have
// raised it). A file that has the layout already is left alone.
func (r *canonicalRun) layout() ([]FixRound, error) {
	var cands []fixCand
	for _, f := range r.layoutFiles() {
		text := r.ov.files[f.path]
		out, err := format.SourceAt(f.path, []byte(text), r.version)
		if err != nil {
			return nil, usagef("cannot format %s: %v", f.shown, err)
		}
		if string(out) != text {
			cands = append(cands, wholeFile(f.path, f.shown, text, string(out)))
		}
	}
	return r.one(layoutPhase, cands)
}

// heldLayout adds the files that formatting for a newer `mk` would change, by
// the first release that does.
func (r *canonicalRun) heldLayout(held []HeldRound) ([]HeldRound, error) {
	if err := r.clean(); err != nil {
		return nil, err
	}
	n := map[format.Version]int{}
	for _, f := range r.layoutFiles() {
		text := r.ov.files[f.path]
		for _, v := range []format.Version{format.V014, format.V016} {
			if r.version.AtLeast(v) {
				continue
			}
			if out, err := format.SourceAt(f.path, []byte(text), v); err == nil && string(out) != text {
				n[v]++
				break
			}
		}
	}
	for _, v := range []format.Version{format.V014, format.V016} {
		if n[v] > 0 {
			held = append(held, HeldRound{Phase: layoutPhase, Needs: v.String(), Places: n[v]})
		}
	}
	return held, nil
}

// layoutFile is a file mk fmt lays out, and its path in reports.
type layoutFile struct{ path, shown string }

func (r *canonicalRun) layoutFiles() []layoutFile {
	var files []layoutFile
	for _, m := range r.cur.subjectMods() {
		for _, f := range m.files {
			if f.src == nil {
				continue
			}
			if p := r.cur.osPath(r.res.Sources, f.src.ID, r.ov); p != "" {
				files = append(files, layoutFile{p, f.src.Path})
			}
		}
	}
	if p := r.manifest(); p != "" {
		files = append(files, layoutFile{p, r.s.root.prefix + "pkg.mk"})
	}
	slices.SortFunc(files, func(a, b layoutFile) int { return strings.Compare(a.path, b.path) })
	return slices.Compact(files)
}

// wholeFile is a candidate that gives a file new text, as the one edit from
// the first byte that differs to the last.
func wholeFile(path, shown, was, now string) fixCand {
	from := 0
	for from < len(was) && from < len(now) && was[from] == now[from] {
		from++
	}
	end := 0
	for end < len(was)-from && end < len(now)-from && was[len(was)-1-end] == now[len(now)-1-end] {
		end++
	}
	ed := diag.Edit{Text: now[from : len(now)-end]}
	ed.Span.Start, ed.Span.End = uint32(from), uint32(len(was)-end)
	l, c := lineColOf(was, ed.Span.Start)
	return fixCand{path: path, edits: []diag.Edit{ed},
		applied: AppliedFix{At: shown + ":" + itoaQ(l) + ":" + itoaQ(c), Why: "laid out as mk fmt writes it"}}
}

// FixTargets are the targets for `mk fix --all-targets`: cfg's own, then one
// for each other selection of the manifest, std's under cfg.StdTests. A file
// that only another target reads is a file of that target's run.
func FixTargets(cfg Config) ([]types.Target, error) {
	s, err := NewSession(cfg)
	if err != nil {
		return nil, err
	}
	w := newWorld(s.cfg)
	ms := w.newManifestStep(w.stdTree())
	man, ds := ms.load(w.stdTree(), stdLayout.Manifest, "")
	if len(ds) == 0 && cfg.StdTests == "" {
		man = nil
		if s.root.kind == rootPackage {
			man, ds = ms.load(w.diskTree(s.root.dir, s.root.prefix), "pkg.mk", "main")
		}
	}
	if len(ds) > 0 {
		return nil, usagef("the manifest does not check: %s", ds[0].Message)
	}
	out := []types.Target{s.cfg.Target}
	if man == nil {
		return out, nil
	}
	for _, ts := range man.Targets {
		if t, ok := selectionTarget(ts); ok && !ts.Matches(s.cfg.Target) {
			out = append(out, t)
		}
	}
	return out, nil
}

// otherTargets are the targets beside the session's own that the subject's
// manifest selects modules for, in types.AllTargets order.
func (r *canonicalRun) otherTargets() []types.Target {
	man := r.cur.pkgMan
	if r.s.cfg.StdTests != "" {
		man = r.cur.stdMan
	}
	if man == nil {
		return nil
	}
	var out []types.Target
	for _, t := range types.AllTargets() {
		if t.Name != r.cur.cfg.Target.Name && slices.ContainsFunc(man.Targets, func(ts TargetSel) bool { return ts.Matches(t) }) {
			out = append(out, t)
		}
	}
	return out
}

// proveTargets checks the overlay under the other targets, puts back the files
// that fail there, and drops their edits from rounds.
func (r *canonicalRun) proveTargets(rounds []FixRound, before map[string]string) ([]FixRound, []string, error) {
	if len(rounds) == 0 {
		return rounds, nil, nil
	}
	if err := r.clean(); err != nil {
		return nil, nil, err
	}
	targets := r.otherTargets()
	if len(targets) == 0 {
		return rounds, nil, nil
	}
	r.cur, r.res = nil, Result{} // one session at a time
	// failing are the files with an error under t, all false when t cannot be
	// checked at all.
	failing := func(t types.Target) (files map[string]bool, clean bool, err error) {
		r.say("checking the result for %s", t.Name)
		cfg := r.s.cfg
		cfg.ReadFile, cfg.Target = r.ov.read, t
		cfg.GenView, cfg.KeepSyntax, cfg.KeepSyntaxFor, cfg.MaxDiags, cfg.ReleaseFront = false, false, nil, diag.NoCap, true
		cfg.LazyStd = cfg.StdTests == ""
		if t.Arch != r.s.cfg.Target.Arch {
			cfg.CPU = ""
		}
		ns, err := NewSession(cfg)
		if err != nil {
			return nil, false, err
		}
		res := ns.Check()
		files = map[string]bool{}
		for _, e := range res.Report.Diags {
			files[ns.osPath(res.Sources, e.Diag.At.File, r.ov)] = true
		}
		return files, len(res.Report.Diags) == 0, nil
	}
	back := map[string]bool{}
	var notes, unproven []string
	for again := true; again; {
		again = false
		for _, t := range targets {
			if slices.Contains(unproven, t.Name) {
				continue
			}
			files, clean, err := failing(t)
			if err != nil {
				return nil, nil, err
			}
			if clean {
				continue
			}
			var put []string
			for p := range files {
				if r.changed[p] && !back[p] && r.ov.files[p] != before[p] {
					put = append(put, p)
				}
			}
			if len(put) == 0 {
				// Not a file of ours, or one that has its old text: was
				// the target clean before?
				now := r.ov.snapshot()
				r.ov.restore(before)
				_, was, err := failing(t)
				r.ov.restore(now)
				if err != nil {
					return nil, nil, err
				}
				if !was {
					unproven = append(unproven, t.Name)
					continue
				}
				for p := range r.changed {
					if !back[p] {
						put = append(put, p)
					}
				}
			}
			if len(put) == 0 {
				unproven = append(unproven, t.Name)
				continue
			}
			slices.Sort(put)
			for _, p := range put {
				back[p] = true
				r.ov.files[p] = before[p]
				notes = append(notes, "note: "+p+": left as it was, its rewrite does not check for "+t.Name)
			}
			again = true // a file put back is checked with the others' new text
			break
		}
	}
	if len(back) > 0 {
		var left []FixRound
		for _, fr := range rounds {
			fr.Applied = slices.DeleteFunc(fr.Applied, func(a AppliedFix) bool { return back[a.path] })
			if len(fr.Applied) > 0 {
				left = append(left, fr)
			}
		}
		rounds = left
		for p := range back {
			delete(r.changed, p)
		}
		if err := r.clean(); err != nil {
			return nil, nil, err
		}
		if len(r.res.Report.Diags) > 0 {
			r.ov.restore(before)
			clear(r.changed)
			r.cur, r.res = nil, Result{}
			return nil, append(notes, "note: nothing was rewritten: the files left as they were do not check beside the others"), r.clean()
		}
	}
	if len(unproven) > 0 {
		notes = append(notes, "note: not checked for "+strings.Join(unproven, ", ")+", where the package had errors before")
	}
	return rounds, notes, r.clean()
}
