// Why: a package's test_deps are resolved whenever it is checked, so its
// test blocks type-check, but a library must not come to depend on them.
//
// What: TestDepUses, E0217 test-dep-outside-test for every use of a
// test_deps name outside a `test` block (in a body, a signature, a type or
// a global); the import line itself is allowed. TestDepHoles, the same for
// the names in formats.
//
// How: the rule reads resolve's side tables only. Every use of another
// package's module goes through the file's import binding (an import has no
// selective form), which resolve records as a module or item reference on
// the node that names it.

package check

import (
	"mk/internal/ast"
	"mk/internal/diag"
	"mk/internal/resolve"
	"mk/internal/types"
)

// TestDepUses is E0217 for each use, outside a test block of info's
// module, of a name that resolves into a module the file imports through
// a test dependency: isTest reports whether an import path's first
// segment is a test_deps name of the module's package. The judgement is
// per file and per import binding, not per module: one package can be
// bound under a deps name in one file and a test_deps name in another,
// and only the test_deps binding's uses are reported. A module a file
// binds both ways is never reported in that file. Each use is reported
// once, at the outermost node that names it.
func TestDepUses(info *resolve.Info, items *types.Items, isTest func(importPath string) bool) []*diag.Diagnostic {
	if info == nil || isTest == nil {
		return nil
	}
	var out []*diag.Diagnostic
	for _, fi := range info.Files {
		if fi == nil || fi.File == nil {
			continue
		}
		test := testImports(fi, isTest)
		if len(test) == 0 {
			continue
		}
		for _, it := range fi.File.Items {
			switch it.(type) {
			case *ast.TestItem, *ast.Import:
				continue // a test block, or the import line: allowed
			}
			ast.Inspect(it, func(n ast.Node) bool {
				if n == nil {
					return false
				}
				id := n.ID()
				if id == ast.NoNode || int(id) >= len(fi.Refs) {
					return true
				}
				d := testUse(info, items, test, fi.Refs[id], n)
				if d == nil {
					return true
				}
				out = append(out, d)
				return false
			})
		}
	}
	return out
}

// TestDepHoles is TestDepUses for the names in the holes of formats, which
// only a checked body tells from text: body gives the body of an item that
// has such a name.
func TestDepHoles(info *resolve.Info, items *types.Items, isTest func(importPath string) bool, body func(types.ItemID) *Body) []*diag.Diagnostic {
	var out []*diag.Diagnostic
	for _, ii := range info.Items {
		if len(ii.Holes) == 0 || inTest(items, ii.Item) {
			continue
		}
		test := testImports(info.Files[ii.File], isTest)
		if len(test) == 0 {
			continue
		}
		for _, h := range ii.Holes {
			for _, x := range h.Lit.Holes {
				ast.Inspect(x, func(n ast.Node) bool {
					if n == nil {
						return false
					}
					d := testUse(info, items, test, h.Ref(n.ID()), n)
					if d == nil {
						return true
					}
					if b := body(ii.Item); b != nil && b.HoleRefs[n.ID()].Kind != resolve.RefNone {
						out = append(out, d)
					}
					return false
				})
			}
		}
	}
	return out
}

// inTest reports whether an item is a test block or a literal in one.
func inTest(items *types.Items, id types.ItemID) bool {
	it := items.Get(id)
	for it.Kind == types.KindLiteral && it.Owner != types.NoItem {
		it = items.Get(it.Owner)
	}
	return it.Kind == types.KindTest
}

// testImports maps the modules fi imports through a test dependency only to
// their import paths.
func testImports(fi *resolve.FileInfo, isTest func(importPath string) bool) map[types.ModuleID]string {
	test := map[types.ModuleID]string{}
	plain := map[types.ModuleID]bool{}
	for _, b := range fi.Imports {
		if b.Module == types.NoModule || b.Node == ast.NoNode {
			continue
		}
		if isTest(b.Path) {
			test[b.Module] = b.Path
		} else {
			plain[b.Module] = true
		}
	}
	for m := range plain {
		delete(test, m)
	}
	return test
}

// testUse is the E0217 of a node that r resolves into a module of test, nil
// for any other.
func testUse(info *resolve.Info, items *types.Items, test map[types.ModuleID]string, r resolve.Ref, n ast.Node) *diag.Diagnostic {
	var mod types.ModuleID
	switch r.Kind {
	case resolve.RefModule:
		mod = types.ModuleID(r.A)
	case resolve.RefItem:
		if items == nil {
			return nil
		}
		mod = items.Get(types.ItemID(r.A)).Module
	default:
		return nil
	}
	name, ok := test[mod]
	if !ok || mod == info.Module {
		return nil
	}
	return diag.New(diag.E0217, n.Span(),
		"module "+name+" comes from a test dependency (test_deps), so its names may be used only inside test blocks").
		Text("module", name).
		Alt("move the use into a test block, or move the dependency from test_deps to deps")
}
