// Why: a rewrite that still checks is not yet the same program. The middle
// form of a body says what it does, so two versions of a file are compared by
// it: `mk fix --canonical` for the rounds that promise an unchanged body, and
// tools/mirdiff for a whole tree.
//
// What: BodyText and Session.BodyTexts, the middle form of every body of the
// subject by item key, as printed and in normalBody's form.
//
// How: mir.Printer names types, items and constants by their text, never by a
// number of the session, and prints no source position but those in the
// constants of trace hooks, which withoutSites takes out with the source text
// of a failed assert, so the texts of two
// sessions compare.

package driver

import (
	"strconv"
	"strings"

	"mk/internal/mir"
	"mk/internal/types"
)

// BodyText is one body's middle form: as printed, and without the temporaries
// that only carry a value (mirnormal.go).
type BodyText struct {
	Exact, Normal string
}

// BodyTexts are the bodies of the package's own modules, or of the std modules
// Config.StdTests selects, by item key. It needs a Check that ended clean; nil
// without one.
func (s *Session) BodyTexts() map[string]BodyText {
	out := map[string]BodyText{}
	s.eachBody(func(it *types.Item, p *mir.Printer, b *mir.Body) {
		out[it.Key.String()] = BodyText{Exact: withoutSites(p.Print(b)), Normal: normalBody(p, b, s.onlyFormats)}
	})
	if len(out) == 0 {
		return nil
	}
	return out
}

// withoutSites takes the source places out of a printed body: the constant of
// type &Site that std.rt's trace hooks are called with holds the file, line and
// column of a try, a fail or an assert. The hooks of a failed assert get the
// source text of its condition too, which any rewrite in it changes; the
// condition itself, and the two sides they print, stay.
func withoutSites(text string) string {
	const call, site = " = call std.rt.", "const &Site &Site{"
	if !strings.Contains(text, site) {
		return text
	}
	lines := strings.Split(text, "\n")
	for i, l := range lines {
		at := strings.Index(l, site)
		if at < 0 || !strings.Contains(l[:at], call) {
			continue
		}
		end, depth := at+len(site), 1
		for ; end < len(l) && depth > 0; end++ {
			switch l[end] {
			case '{':
				depth++
			case '}':
				depth--
			}
		}
		rest := l[end:]
		if hook := l[strings.Index(l, call)+len(call) : at]; hook == "AssertText(" || strings.HasPrefix(hook, "AssertSides[") {
			if s, ok := strings.CutPrefix(rest, ", const str "); ok {
				if q, err := strconv.QuotedPrefix(s); err == nil {
					rest = ", const str" + s[len(q):]
				}
			}
		}
		lines[i] = l[:at] + "const &Site" + rest
	}
	return strings.Join(lines, "\n")
}

// eachBody calls f with every body of the subject's modules, in their order.
func (s *Session) eachBody(f func(it *types.Item, p *mir.Printer, b *mir.Body)) {
	if s == nil || s.w == nil || s.w.sem5 == nil {
		return
	}
	p := &mir.Printer{Types: s.w.tab, Items: s.w.items}
	for _, m := range s.subjectMods() {
		if m.mod == nil {
			continue
		}
		for _, id := range m.mod.Items {
			if e := s.w.sem5.body(id); e != nil && e.mir != nil {
				f(s.w.items.Get(id), p, e.mir)
			}
		}
	}
}

// CheckedBodies checks cfg's subject and gives its bodies, or the report when
// it does not check clean (tools/mirdiff).
func CheckedBodies(cfg Config) (map[string]BodyText, string, error) {
	cfg.MaxDiags = DefaultTextCap
	cfg.ReleaseFront, cfg.keepSubjectSyntax = true, true
	cfg.LazyStd = cfg.StdTests == ""
	s, err := NewSession(cfg)
	if err != nil {
		return nil, "", err
	}
	if res := s.Check(); len(res.Report.Diags) > 0 {
		var b strings.Builder
		_ = res.WriteReport(&b, false)
		return nil, b.String(), nil
	}
	return s.BodyTexts(), "", nil
}
