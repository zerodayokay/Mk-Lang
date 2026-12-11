// Why: a generated declaration, its quote and its input are in different files.
// What: source positions for forward and reverse navigation through generation.
// How: consult the generator's span table in a session retaining syntax.
package driver

import (
	"mk/internal/source"
	"mk/internal/types"
	"slices"
)

type GenerationLink struct {
	Role  string          `json:"role"`
	Start source.Position `json:"start"`
	End   source.Position `json:"end"`
}

func (s *Session) GenerationLinks(path string, offset uint32, reverse bool) []GenerationLink {
	if s.w == nil || s.p == nil {
		return nil
	}
	file, ok := s.w.sm.ByPath(path)
	if !ok {
		return nil
	}
	matches := func(sp source.Span) bool { return file.ID == sp.File && sp.Start <= offset && offset < sp.End }
	var links []GenerationLink
	add := func(role string, sp source.Span) {
		if sp.File == source.NoFile {
			return
		}
		link := GenerationLink{role, s.pos(sp.Start, sp.File), s.pos(sp.End, sp.File)}
		if !slices.Contains(links, link) {
			links = append(links, link)
		}
	}
	for _, m := range s.pkgMods() {
		if m.mod == nil || m.gen == nil || m.gen.out == nil || m.gen.out.File == nil {
			continue
		}
		out := m.gen.out
		for _, p := range out.Provenance {
			dest := source.Span{File: out.File.ID, Start: p.Start, End: p.End}
			if reverse {
				if matches(p.Quote) || matches(p.Input) {
					add("consumer", dest)
				}
			} else if matches(dest) {
				add("member", p.Input)
				add("quote", p.Quote)
			}
		}
		for _, id := range m.mod.Items {
			it := s.w.items.Get(id)
			o := it.Origin
			if o == nil {
				continue
			}
			var generator source.Span
			if run, ok := s.w.items.ByKey(o.GenRun); ok {
				if d, ok := s.w.items.Get(run).Decl.(*types.GenDecl); ok && d.Generator != types.NoItem {
					generator = s.w.items.Get(d.Generator).Span
				}
			}
			if reverse {
				if matches(o.Gen) || matches(o.Emitter) || matches(generator) {
					add("declaration", it.Span)
				}
			} else if matches(o.Output) {
				add("emit", o.Emitter)
				add("invocation", o.Gen)
				add("generator", generator)
			}
		}
	}
	return links
}
