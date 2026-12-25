// Why: the fix loop and core verifier must agree on which files can be
// edited and what counts as progress, independently of the fix rounds.
//
// What: AppliedFix, better, internalCount, fixCand, Session.osPath,
// nonOverlapping and overlay.
//
// How: compare diagnostic reports, resolve edits to files read by the
// overlay, and try edits on normalized text without writing to disk.

package driver

import (
	"maps"
	"path/filepath"
	"sort"
	"strings"
	"sync"

	"mk/internal/diag"
	"mk/internal/source"
)

// AppliedFix is one proven fix the loop kept.
type AppliedFix struct {
	Code diag.Code
	At   string // file:line:col of the diagnostic
	Why  string
	path string // the file edited, set by the canonical stage
}

// better reports whether report a is progress over b: a later phase, or
// the same phase with fewer diagnostics.
func better(a, b diag.Report) bool {
	// An edit that makes the compiler fail is never progress, whatever the
	// other diagnostics do (PhaseInternal sorts first, but an E0000 beside
	// later-phase errors leaves Report.Phase at the later phase).
	if internalCount(a) > internalCount(b) {
		return false
	}
	if len(a.Diags) == 0 {
		return true
	}
	if a.Phase != b.Phase {
		return a.Phase > b.Phase
	}
	return len(a.Diags) < len(b.Diags)
}

func internalCount(r diag.Report) int {
	n := 0
	for _, e := range r.Diags {
		if e.Diag.Code == diag.E0000 {
			n++
		}
	}
	return n
}

// fixCand is one proven fix with its edits resolved to an OS path and
// byte offsets in the overlay's text.
type fixCand struct {
	path  string
	edits []diag.Edit
	// paths are the edits' files, one for each, when they are not all in
	// path.
	paths   []string
	applied AppliedFix
	// parts are what is tried in its place when it is refused: its edits, or
	// some of them, as candidates of their own (prover.halve).
	parts []fixCand
	// d is the diagnostic the fix came from (nil for a rewrite round's).
	d *diag.Diagnostic
}

// pathOf is the file of the candidate's edit i.
func (c fixCand) pathOf(i int) string {
	if c.paths != nil {
		return c.paths[i]
	}
	return c.path
}

// osPath maps a source file of the report to the package file it was read
// from, or "" for std, a generated file or anything the overlay never read.
func (s *Session) osPath(sm *source.SourceMap, id source.FileID, ov *overlay) string {
	f := sm.File(id)
	if f == nil {
		return ""
	}
	if s.cfg.StdTests != "" {
		return s.stdOSPath(f.Path, ov)
	}
	rel, ok := strings.CutPrefix(f.Path, s.root.prefix)
	if !ok {
		return ""
	}
	p := filepath.Clean(filepath.Join(s.root.dir, filepath.FromSlash(rel)))
	if !ov.wasRead(p) {
		return ""
	}
	return p
}

// nonOverlapping keeps, in report order, the fixes whose edits overlap no
// edit kept before (the rest come back next round).
func nonOverlapping(cs []fixCand) []fixCand {
	var out []fixCand
	taken := map[string][][2]uint32{}
	for _, c := range cs {
		clash := false
		for i, e := range c.edits {
			for _, r := range taken[c.pathOf(i)] {
				if e.Span.Start < r[1] && r[0] < e.Span.End || e.Span.Start == r[0] {
					clash = true
				}
			}
		}
		if clash {
			continue
		}
		for i, e := range c.edits {
			taken[c.pathOf(i)] = append(taken[c.pathOf(i)], [2]uint32{e.Span.Start, e.Span.End})
		}
		out = append(out, c)
	}
	return out
}

// overlay is the fix loop's view of the package files: edited text by OS
// path, read through to the session's ReadFile otherwise. It keeps the
// normalized text a diagnostic's offsets index.
type overlay struct {
	mu    sync.Mutex
	files map[string]string // edited or read files, normalized
	was   map[string]string // files as read, normalized
	seen  map[string]bool
	base  func(string) ([]byte, error)
}

func (o *overlay) read(p string) ([]byte, error) {
	p = filepath.Clean(p)
	o.mu.Lock()
	defer o.mu.Unlock()
	if o.seen == nil {
		o.seen = map[string]bool{}
	}
	if t, ok := o.files[p]; ok {
		o.seen[p] = true
		return []byte(t), nil
	}
	b, err := o.base(p)
	if err == nil {
		o.seen[p] = true
		o.files[p] = source.Normalize(b)
		if o.was == nil {
			o.was = map[string]string{}
		}
		o.was[p] = o.files[p]
	}
	return b, err
}

func (o *overlay) wasRead(p string) bool {
	o.mu.Lock()
	defer o.mu.Unlock()
	return o.seen[p]
}

func (o *overlay) snapshot() map[string]string {
	o.mu.Lock()
	defer o.mu.Unlock()
	m := make(map[string]string, len(o.files))
	for k, v := range o.files {
		m[k] = v
	}
	return m
}

// restore makes the overlay's text m's again. It installs a copy, so m stays
// the snapshot it was: a later apply must not edit it, or restoring m once
// more (applyProven does, around its bisection) would bring back edits that
// were rejected.
func (o *overlay) restore(m map[string]string) {
	o.mu.Lock()
	o.files = maps.Clone(m)
	o.mu.Unlock()
}

// apply makes every edit of the set, per file from the last offset back.
func (o *overlay) apply(set []fixCand) {
	o.mu.Lock()
	defer o.mu.Unlock()
	byFile := map[string][]diag.Edit{}
	var paths []string
	for _, c := range set {
		for i, e := range c.edits {
			p := c.pathOf(i)
			if _, ok := byFile[p]; !ok {
				paths = append(paths, p)
			}
			byFile[p] = append(byFile[p], e)
		}
	}
	sort.Strings(paths)
	for _, p := range paths {
		text := o.files[p]
		es := byFile[p]
		sort.SliceStable(es, func(i, j int) bool { return es[i].Span.Start > es[j].Span.Start })
		for _, e := range es {
			if int(e.Span.End) > len(text) || e.Span.Start > e.Span.End {
				continue
			}
			text = text[:e.Span.Start] + e.Text + text[e.Span.End:]
		}
		o.files[p] = text
	}
}
