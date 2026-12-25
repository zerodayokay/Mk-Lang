// Why: the formatter writes the short forms of a release, and a package that
// says it builds with an older mk must not be given forms that mk cannot read.
//
// What: Version with AtLeast, Newest, the versions short forms arrived in,
// ManifestVersion, and VersionFor, the version of the package a file is in.
//
// How: the nearest pkg.mk at or above a file decides, by the `mk` field of its
// manifest, read from the tokens alone, since a file is formatted without
// checking its package. No manifest, or one with no `mk`, means the newest.

package format

import (
	"os"
	"path/filepath"
	"strconv"
	"strings"

	"mk/internal/ast"
	"mk/internal/syntax"
)

// Version is a language version, X.Y of an mk release.
type Version struct{ Major, Minor int }

// The releases that brought forms the tools write, and the newest one.
var (
	V014   = Version{0, 14} // bare `else return`, `x` for `x: x`
	V016   = Version{0, 16} // try blocks, `.Variant`, names in holes, `is`, commas in `if`
	Newest = V016
)

// AtLeast reports whether v is o or later.
func (v Version) AtLeast(o Version) bool {
	return v.Major > o.Major || v.Major == o.Major && v.Minor >= o.Minor
}

func (v Version) String() string { return strconv.Itoa(v.Major) + "." + strconv.Itoa(v.Minor) }

// ManifestVersion reads `mk: "X.Y"` or `mk: "X.Y.Z"` from a manifest's text;
// false when it has none that reads as a version.
func ManifestVersion(text string) (Version, bool) {
	toks, _ := syntax.Lex(0, text)
	var sig []ast.Token
	for _, t := range toks {
		switch t.Kind {
		case ast.TokWhitespace, ast.TokNewline, ast.TokComment, ast.TokDocComment, ast.TokTerm:
		default:
			sig = append(sig, t)
		}
	}
	str := func(t ast.Token) string { return text[t.Start:t.End()] }
	for i := 0; i+2 < len(sig); i++ {
		if sig[i].Kind != ast.TokIdent || str(sig[i]) != "mk" || sig[i+1].Kind != ast.TokColon || sig[i+2].Kind != ast.TokStr {
			continue
		}
		parts := strings.Split(strings.Trim(str(sig[i+2]), `"`), ".")
		if len(parts) < 2 {
			return Version{}, false
		}
		major, err1 := strconv.Atoi(parts[0])
		minor, err2 := strconv.Atoi(parts[1])
		return Version{major, minor}, err1 == nil && err2 == nil
	}
	return Version{}, false
}

// VersionFor is the version of the package the file at path belongs to.
func VersionFor(path string) Version {
	abs, err := filepath.Abs(path)
	if err != nil {
		return Newest
	}
	for dir := filepath.Dir(abs); ; {
		if raw, err := os.ReadFile(filepath.Join(dir, "pkg.mk")); err == nil {
			if v, ok := ManifestVersion(string(raw)); ok {
				return v
			}
			return Newest
		}
		up := filepath.Dir(dir)
		if up == dir {
			return Newest
		}
		dir = up
	}
}
