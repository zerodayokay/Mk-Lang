// Why: a rewrite of a format call may give its record other names, another
// order or fewer fields. That is the same call only when the callee does
// nothing with the record but format it. A function of Print's shape is free
// to do more: ask for SizeOf of the record's type, test the type, walk the
// names, or write the text of the format as it stands.
//
// What: onlyFormats, which says that a function of Print's shape hands its text
// and its record on to such functions and does nothing else with them.
//
// How: the body is read. The names of the text and of the record may stand only
// together, as the last two arguments of a call to a function for which the
// same holds, and the name of the record's type only at the record's
// parameter. Print is where this ends. std's own functions are taken as they
// are: TestStdOnlyFormats reads them. A function of a dependency, whose body
// may or may not be there with the cache, and one that calls itself are no.
// So is one of a module that pkg.Select chose and one that a gen line wrote:
// for another target its body may be another, and the rewritten call is the
// same text for all of them.

package driver

import (
	"slices"

	"mk/internal/ast"
	"mk/internal/types"
)

func (s *Session) onlyFormats(fn types.ItemID) bool {
	if s.w == nil || s.w.sem5 == nil || !s.printShaped(fn, s.w.sem5.known.Format) {
		return false
	}
	file := s.w.items.Get(fn).Span.File
	if m, _ := s.moduleOfFile(file); m != nil && !m.std {
		written := slices.ContainsFunc(m.files, func(f *fileNode) bool { return f.src != nil && f.src.ID == file })
		return !m.selected && written && slices.Contains(s.subjectMods(), m) && s.handsOn(m, fn)
	}
	return isStdPath(s.w.items.Module(s.w.items.Get(fn).Module).Path)
}

// handsOn is onlyFormats read from the body of fn, a function of module m.
func (s *Session) handsOn(m *modNode, fn types.ItemID) bool {
	mm := s.memo()
	if mm == nil || m.cmod == nil {
		return false
	}
	if mm.handsOn == nil {
		mm.handsOn = map[types.ItemID]bool{}
	}
	if yes, ok := mm.handsOn[fn]; ok {
		return yes
	}
	mm.handsOn[fn] = false // while it is read: a function that calls itself
	yes := s.readHandsOn(m, fn)
	mm.handsOn[fn] = yes
	return yes
}

func (s *Session) readHandsOn(m *modNode, fn types.ItemID) bool {
	b := s.body(m, fn)
	if b == nil {
		return false
	}
	fd, ok := b.Node.(*ast.FuncDecl)
	if !ok || fd.Sig == nil || fd.Body == nil || len(fd.Sig.Params) < 2 {
		return false
	}
	f, rec := fd.Sig.Params[len(fd.Sig.Params)-2], fd.Sig.Params[len(fd.Sig.Params)-1]
	recType, ok := rec.Type.(*ast.PathType)
	if !ok || recType.Path == nil || len(recType.Path.Names) != 1 || f.Name == nil || rec.Name == nil {
		return false
	}
	tn := recType.Path.Names[0]
	// The three names where they may stand.
	fine := map[*ast.Ident]bool{f.Name: true, rec.Name: true, tn: true}
	if fd.Sig.TypeParams != nil {
		for _, tp := range fd.Sig.TypeParams.Params {
			if tp != nil && tp.Name != nil && tp.Name.Name == tn.Name {
				fine[tp.Name] = true
			}
		}
	}
	ast.Inspect(fd.Body, func(n ast.Node) bool {
		call, ok := n.(*ast.CallExpr)
		if !ok || len(call.Args) < 2 {
			return n != nil
		}
		x, y := call.Args[len(call.Args)-2], call.Args[len(call.Args)-1]
		if x == nil || y == nil || x.Name != nil || y.Name != nil {
			return true
		}
		a, ok1 := x.Value.(*ast.Ident)
		c, ok2 := y.Value.(*ast.Ident)
		if ok1 && ok2 && a.Name == f.Name.Name && c.Name == rec.Name.Name && s.onlyFormats(s.calledItem(b, call.Fun)) {
			fine[a], fine[c] = true, true
		}
		return true
	})
	only := true
	ast.Inspect(fd, func(n ast.Node) bool {
		if id, ok := n.(*ast.Ident); ok && !fine[id] && (id.Name == f.Name.Name || id.Name == rec.Name.Name || id.Name == tn.Name) {
			only = false
		}
		return n != nil
	})
	return only
}
