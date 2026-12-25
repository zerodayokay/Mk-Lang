// Why: a name in a hole of a format string is a use like any other, but the
// token scan sees one string.
// What: holeTokens, the names a string token holds; holeCursor, a cursor on
// one; holesSpell, whether strings may use a name; stringPieces, a string cut
// at the names a call reads.
// How: the scan only offers candidates. Whether one is a name or text is what
// the last check says (driver.Session), so nothing here answers for a string
// the check did not see; a rename without a check refuses instead.

package lsp

import "strings"

// holeTokens are the name tokens in the holes of string token t: each name of
// a hole that starts with a name or a field path.
func holeTokens(text string, t token) []token {
	if t.Kind != tString {
		return nil
	}
	var out []token
	for i := t.Start; i < t.End; i++ {
		if text[i] != '{' {
			continue
		}
		if i+1 < t.End && text[i+1] == '{' {
			i++
			continue
		}
		if i > t.Start+1 && text[i-1] == 'u' && text[i-2] == '\\' {
			continue
		}
		var names []token
		j := i + 1
		for j < t.End && isIdentStart(text[j]) {
			k := j
			for k < t.End && isIdentByte(text[k]) {
				k++
			}
			names = append(names, token{Kind: tIdent, Start: j, End: k})
			j = k
			if j < t.End && text[j] == '.' {
				j++
				continue
			}
			break
		}
		if j < t.End && (text[j] == '}' || text[j] == ':') && len(names) > 0 && text[j-1] != '.' {
			out = append(out, names...)
			i = j
		}
	}
	return out
}

// holeCursor is the cursor on a name in a string, where the last check says a
// call reads it. Its tokens are the file's with the string cut at that name.
func (s *Server) holeCursor(f srcFile, ct []token, off int) (cursor, bool) {
	for i, t := range ct {
		if t.Start > off {
			break
		}
		if t.Kind != tString || off > t.End {
			continue
		}
		hs := holeTokens(f.text.s, t)
		for k, h := range hs {
			if off < h.Start || off > h.End {
				continue
			}
			if _, _, ok := s.symbolAtCursor(s.rootOfPath(f.path), f, h.Start); !ok {
				return cursor{}, false
			}
			cut := append([]token(nil), ct[:i]...)
			cut = append(cut, token{Kind: tString, Start: t.Start, End: h.Start}, h, token{Kind: tString, Start: h.End, End: t.End})
			c := cursor{f: f, ct: append(cut, ct[i+1:]...), i: i + 1, name: f.text.s[h.Start:h.End]}
			if k > 0 && hs[k-1].End+1 == h.Start && f.text.s[hs[k-1].End] == '.' {
				c.qual = f.text.s[hs[k-1].Start:hs[k-1].End]
			}
			return c, true
		}
	}
	return cursor{}, false
}

// holesSpell reports whether a hole of the strings among ct spells name.
func holesSpell(text string, ct []token, name string) bool {
	for _, t := range ct {
		for _, h := range holeTokens(text, t) {
			if text[h.Start:h.End] == name {
				return true
			}
		}
	}
	return false
}

// textRenameHole is the reason a rename by the text alone is refused: of a
// name whose uses the check does not list for a rename, an import's or a
// record field's, or of any name without a check.
func (s *Server) textRenameHole(c cursor) string {
	name := c.name
	if _, _, ok := s.symbolAtCursor(s.rootOfPath(c.f.path), c.f, c.ct[c.i].Start); ok {
		return "cannot rename " + name + ": a string has a hole of that name, and a rename of an import or a record field does not edit strings"
	}
	return "cannot rename " + name + ": a string has a hole of that name, and the package was not checked, so whether the hole reads it is not known"
}

// stringPieces gives emit the pieces of string token t: the names in names
// with their classes, and the text between them.
func stringPieces(text string, t token, names map[int][2]int, emit func(start, end int, cl tokClass, mods int)) {
	at := t.Start
	if strings.IndexByte(text[t.Start:t.End], '{') >= 0 {
		for _, h := range holeTokens(text, t) {
			if nc, ok := names[h.Start]; ok {
				emit(at, h.Start, class(text, t), 0)
				emit(h.Start, h.End, tokClass(nc[0]), nc[1])
				at = h.End
			}
		}
	}
	emit(at, t.End, class(text, t), 0)
}
