// Why: the formatter writes the short forms of a release, and a package that
// says it builds with an older mk must not be given forms that mk cannot read.
//
// What: Version with AtLeast, Newest, the versions short forms arrived in,
// ManifestVersion, and VersionFor, the version of the package a file is in.
//
// How: the nearest pkg.mk at or above a file decides, by the `mk` field of the
// Package it declares, read from the tree, since a file is formatted without
// checking its package. No manifest, or one with no `mk`, means the newest. A
// value the tree does not tell, a call's, means the oldest: the long forms are
// right in every version, and the short ones only in some.

package format

import (
	"os"
	"path/filepath"
	"strconv"
	"strings"

	"mk/internal/ast"
	"mk/internal/source"
	"mk/internal/syntax"
)

// Version is a language version, X.Y of an mk release.
type Version struct{ Major, Minor int }

// The releases that brought forms the tools write, and the newest one.
var (
	Oldest = Version{0, 0}
	V014   = Version{0, 14} // bare `else return`, `x` for `x: x`
	V016   = Version{0, 16} // try blocks, `.Variant`, names in holes, `is`, commas in `if`
	Newest = V016
)

// AtLeast reports whether v is o or later.
func (v Version) AtLeast(o Version) bool {
	return v.Major > o.Major || v.Major == o.Major && v.Minor >= o.Minor
}

func (v Version) String() string { return strconv.Itoa(v.Major) + "." + strconv.Itoa(v.Minor) }

// ManifestVersion reads the `mk` field of the Package a manifest's text
// declares: a string, or a constant of the file that is one. It is the newest
// when there is no Package or no such field, or it is "", and Oldest when the
// value cannot be read or is no version.
func ManifestVersion(text string) Version {
	in := source.NewInterner()
	file, ds := syntax.ParseFile(source.NewSourceMap().Add("pkg.mk", []byte(text)), in, syntax.Options{AllowBodiless: true})
	consts := map[string]ast.Expr{}
	for _, it := range file.Items {
		if c, ok := it.(*ast.ConstDecl); ok && c.Name != nil {
			consts[in.Str(c.Name.Name)] = c.Value
		}
	}
	x, ok := consts["Package"]
	if !ok {
		if len(ds) > 0 {
			return Oldest
		}
		return Newest
	}
	// known follows parentheses and names of constants.
	known := func(x ast.Expr) ast.Expr {
		for range len(consts) + maxParens {
			switch y := x.(type) {
			case *ast.ParenExpr:
				x = y.X
			case *ast.Ident:
				if x = consts[in.Str(y.Name)]; x == nil {
					return nil
				}
			default:
				return x
			}
		}
		return nil
	}
	call, ok := known(x).(*ast.CallExpr)
	if !ok {
		return Oldest
	}
	if f, ok := call.Fun.(*ast.FieldExpr); !ok || f.Name == nil || in.Str(f.Name.Name) != "Package" {
		return Oldest
	}
	for _, a := range call.Args {
		name := a.Name
		if name == nil { // `mk` alone is `mk: mk`
			if name, ok = a.Value.(*ast.Ident); !ok {
				return Oldest
			}
		}
		if in.Str(name.Name) != "mk" {
			continue
		}
		lit, ok := known(a.Value).(*ast.BasicLit)
		if !ok {
			return Oldest
		}
		s, ok := syntax.StringValue(lit.Kind, lit.Raw)
		if !ok {
			return Oldest
		}
		return parseVersion(string(s))
	}
	if len(ds) > 0 {
		return Oldest // the field may stand in what did not parse
	}
	return Newest
}

// maxParens bounds the parentheses followed around a value.
const maxParens = 100

// parseVersion reads "X.Y" or "X.Y.Z"; "" is none, so the newest.
func parseVersion(s string) Version {
	if s == "" {
		return Newest
	}
	parts := strings.Split(s, ".")
	if len(parts) != 2 && len(parts) != 3 {
		return Oldest
	}
	var v [3]int
	for i, p := range parts {
		n, err := strconv.ParseUint(p, 10, 31)
		if err != nil {
			return Oldest
		}
		v[i] = int(n)
	}
	return Version{v[0], v[1]}
}

// VersionFor is the version of the package the file at path belongs to.
func VersionFor(path string) Version {
	abs, err := filepath.Abs(path)
	if err != nil {
		return Newest
	}
	for dir := filepath.Dir(abs); ; {
		if raw, err := os.ReadFile(filepath.Join(dir, "pkg.mk")); err == nil {
			return ManifestVersion(source.Normalize(raw))
		}
		up := filepath.Dir(dir)
		if up == dir {
			return Newest
		}
		dir = up
	}
}
