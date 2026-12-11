// Why: effect names should remain ordinary identifiers outside a signature.
// What: effect modifiers on function declarations and callback types.
// How: consume a run only when followed by the name of a function or fn.

package syntax

import "mk/internal/ast"

func (p *parser) effectWord(k int) bool {
	if p.peekKind(k) != ast.TokIdent {
		return false
	}
	switch p.tokText(p.peek(k)) {
	case "nosuspend", "noalloc", "noblock", "nopanic", "nocallback", "nocollect", "collects":
		return true
	}
	return false
}
func (p *parser) effectFnType() bool {
	i := 0
	for p.effectWord(i) {
		i++
	}
	return i > 0 && p.peekKind(i) == ast.TokFn && p.peekKind(i+1) == ast.TokLParen
}
func (p *parser) effectModifiers(callback bool) []string {
	var out []string
	for p.effectWord(0) && (p.peekKind(1) == ast.TokIdent || callback && p.peekKind(1) == ast.TokFn) {
		name := p.tokText(p.tok())
		if callback && name == "collects" {
			p.errHere("collects marks a named collection boundary")
		}
		for _, prior := range out {
			if prior == name {
				p.errHere("repeated effect " + name)
			}
			if prior == "nocollect" && name == "collects" || prior == "collects" && name == "nocollect" {
				p.errHere("collects and nocollect conflict")
			}
		}
		out = append(out, name)
		p.next()
	}
	return out
}
