// Why: scope boundaries and transfers should be visible in the editor.
// What: lifetime hints, advisory warnings and a checked extraction action.
// How: use only the matching checked text and translate normalized UTF-8
// byte offsets through the same encoding as the rest of the language server.

package lsp

import (
	"fmt"
	"slices"
	"strings"

	"mk/internal/driver"
)

func (s *Server) lifetimeWarnings(r *root, served map[string]servedText, add func(string, lspDiagnostic, []codeAction)) {
	for _, doc := range served {
		sf := r.exact.fileOfKey(doc.path)
		if sf == nil {
			continue
		}
		text := newLines(sf.Contents())
		for _, rep := range r.exact.sess.LifetimeReports(sf.Path) {
			for _, d := range rep.Diagnostics {
				severity := 2 // Warning
				if d.Code == "excessive-lifetime" {
					severity = 4 // Hint
				}
				span := text.span(int(d.At.Start), int(d.At.End), s.utf8.Load())
				add(doc.path, lspDiagnostic{Range: span, Severity: severity, Source: "mk", Code: d.Code, Message: d.Message}, nil)
			}
		}
	}
}

func (s *Server) lifetimeHints(f srcFile, from, to int) []inlayHint {
	r := s.rootOfPath(f.path)
	if s.isStdRoot(r) {
		return nil
	}
	x := r.exact
	sf := x.fileOfKey(f.path)
	if sf == nil || sf.Contents() != f.text.s {
		return nil
	}
	u8 := s.utf8.Load()
	var hints []inlayHint
	seen := map[inlayHint]bool{}
	add := func(p driver.LifetimeSite, label, tip string) {
		end := lineEnd(f.text.s, int(p.Start))
		if end < from || end > to {
			return
		}
		hint := inlayHint{Position: f.text.pos(end, u8), Label: label, Tooltip: tip, PaddingLeft: true}
		if !seen[hint] {
			seen[hint] = true
			hints = append(hints, hint)
		}
	}
	for _, rep := range x.sess.LifetimeReports(sf.Path) {
		// Index the labels by registration. Preserve actual LIFO order
		// when several cleanups share a source exit.
		byRegistration := map[driver.LifetimeSite][]string{}
		for _, l := range rep.Locals {
			ref := strings.HasPrefix(l.Type, "&") || strings.HasPrefix(l.Type, "mut ") || strings.HasPrefix(l.Type, "[]")
			if l.Resource == "" && len(l.Moves) == 0 && len(l.Cleanups) == 0 && !ref {
				continue
			}
			if len(l.Ends) == 0 && len(l.Moves) == 0 && len(l.Cleanups) == 0 {
				continue
			}
			tip := fmt.Sprintf("%s: %s (%s), declared on line %d", l.Name, l.Type, l.Ownership, l.Acquired.Line)
			if l.Resource != "" || len(l.Moves) > 0 {
				add(l.Acquired, "acquire "+l.Name, tip)
			} else if ref {
				add(l.Acquired, "borrow "+l.Name, tip)
			}
			if l.LastUse != nil && !slices.Contains(l.Moves, *l.LastUse) {
				add(*l.LastUse, "last use "+l.Name, tip+". Last ordinary use in source order, including derived loans. Loops may revisit it.")
			}
			for _, p := range l.Releases {
				add(p, "cleanup "+l.Name, tip)
			}
			for _, p := range l.Moves {
				add(p, "move "+l.Name, tip)
			}
			for _, d := range l.Cleanups {
				byRegistration[d] = append(byRegistration[d], l.Name)
			}
			if ref && len(l.Cleanups) == 0 {
				for _, p := range l.Ends {
					if p.Start < uint32(len(f.text.s)) && f.text.s[p.Start] == '}' {
						add(p, "scope ends "+l.Name, tip)
					}
				}
			}
		}
		for _, path := range rep.Paths {
			for _, c := range path.Actions {
				label := c.Kind
				if names := byRegistration[c.At]; len(names) > 0 {
					label = "cleanup " + strings.Join(names, ", ")
				}
				if path.Exit == "try" {
					label += " on error"
				}
				add(path.At, label, fmt.Sprintf("%s on %s exit (registered at line %d)", c.Operation, path.Exit, c.At.Line))
			}
		}
	}
	return hints
}

func (s *Server) scopeAction(r *root, f srcFile, rng Range) (codeAction, bool) {
	if !before(rng.Start, rng.End) || s.isStdRoot(r) {
		return codeAction{}, false
	}
	u8 := s.utf8.Load()
	start, end := f.text.off(rng.Start, u8), f.text.off(rng.End, u8)
	if start >= end {
		return codeAction{}, false
	}
	first, last := rng.Start.Line+1, rng.End.Line+1
	if rng.End.Character == 0 {
		last--
	}
	// Do not silently extend a partial expression selection to whole lines.
	if first < 1 || last < first || last > len(f.text.starts) || strings.TrimSpace(f.text.s[f.text.starts[first-1]:start]) != "" {
		return codeAction{}, false
	}
	if rng.End.Character != 0 && strings.TrimSpace(f.text.s[end:lineEnd(f.text.s, end)]) != "" {
		return codeAction{}, false
	}
	x := s.fullExact(r)
	sf := x.fileOfKey(f.path)
	if sf == nil || sf.Contents() != f.text.s {
		return codeAction{}, false
	}
	p, _ := x.sess.ExtractScope(sf.Path, first, last)
	if p == nil {
		return codeAction{}, false
	}
	title := "Extract temporary scope"
	if p.EarlierCleanup {
		title += " (run deferred cleanup earlier)"
	}
	edit := textEdit{Range: f.text.span(int(p.Range.Start), int(p.Range.End), u8), NewText: p.Replacement}
	return codeAction{Title: title, Kind: "refactor.extract", Edit: &workspaceEdit{Changes: map[string][]textEdit{s.uriOf(f.path): {edit}}}}, true
}
