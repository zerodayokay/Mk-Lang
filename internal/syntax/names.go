// Why: a keyword, universe name or primitive type name used as a declared
// name is E0102, and the parser should still read on and offer a rename.
//
// What: nameKind, parseDeclName and checkDeclared for declared names, and
// parsePath.
//
// How: a keyword in name position is read as a name with that text and
// queued for the E0102 of its item (keyword.go). Declaring a universe name
// other than ok and err is E0102 as well, with a free name to use instead.

package syntax

import (
	"mk/internal/ast"
	"mk/internal/diag"
	"mk/internal/source"
)

// nameKind says what a declared name declares, for E0102's fix class: a
// keyword-named local or parameter gets a proven rename, everything else
// alternatives.
type nameKind uint8

const (
	declItem nameKind = iota
	declField
	declParam
	declLocal
	declTypeParam
	declImport
)

// parseDeclName reads a declared name. A keyword is E0102 and read as
// a name with that text; a declared universe or primitive name other than ok
// and err is E0102. With nothing name-like there it reports E0101 and returns
// an empty Ident.
func (p *parser) parseDeclName(kind nameKind) *ast.Ident {
	t := p.tok()
	switch {
	case t.Kind == ast.TokIdent:
		id := p.ident()
		p.checkDeclared(id, kind)
		return id
	case t.Kind.IsKeyword():
		role := kwOther
		if kind == declLocal || kind == declParam {
			role = kwDecl
		}
		at := p.curStart()
		p.keywordAsName(role)
		p.kwNames[p.kwAt[at]].declares = true
		return p.ident()
	}
	p.expected("a name")
	return p.missingIdent()
}

// checkDeclared reports a declared universe or primitive type name. A
// keyword it is given was read as a name before the text around it proved to
// be a pattern.
func (p *parser) checkDeclared(id *ast.Ident, kind nameKind) {
	s := id.Name
	p.kwRole(id.Sp, kwBind)
	if s == source.SymOk || s == source.SymErr {
		return
	}
	var what string
	switch {
	case source.IsPrimitiveType(s):
		what = "is a predeclared type name"
	case source.IsUniverse(s):
		what = "is a universe name"
	default:
		return
	}
	text := p.in.Str(s)
	d := diag.New(diag.E0102, id.Sp, "`"+text+"` "+what).In(diag.PhaseParse)
	d.Text("name", text)
	if kind == declItem || kind == declTypeParam {
		// A top-level name or a type parameter is PascalCase, and E0207
		// refuses its `_`, so no suffix is suggested.
		d.Alt("rename it to a free PascalCase name")
	} else {
		d.Alt("rename it to `" + p.freshLocal(text) + "`")
	}
	p.diags = append(p.diags, d)
}

// itoa formats a small non-negative integer.
func itoa(n int) string {
	if n == 0 {
		return "0"
	}
	var b [20]byte
	i := len(b)
	for n > 0 {
		i--
		b[i] = byte('0' + n%10)
		n /= 10
	}
	return string(b[i:])
}

// parsePath reads Name { "." Name }; keyword segments are E0102.
func (p *parser) parsePath() *ast.Path {
	n := &ast.Path{}
	p.begin(&n.Base)
	n.Names = append(n.Names, p.parseName("a name"))
	for (p.at(ast.TokDot) || p.at(ast.TokColonColon)) && (p.peekKind(1) == ast.TokIdent || p.peekKind(1).IsKeyword()) {
		if p.at(ast.TokColonColon) {
			p.colonColonHabit()
		}
		p.next()
		n.Names = append(n.Names, p.parseName("a name"))
	}
	p.finish(n, &n.Base)
	return n
}
