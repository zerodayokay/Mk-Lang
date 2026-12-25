// Why: `mk fix --canonical --std=<module>` rewrites std's own modules, as
// mk test --std tests them, so the driver needs std modules as a subject
// whose files live on disk.
//
// What: Session.subjectMods, stdOSPath, stdModuleOf, stdSelects and
// StdPathHint.
//
// How: the modules --std selects are read and written under Config.StdDir
// (MK_STD); the embedded std is never the subject. A path into a std tree, or a
// std module's name given as a path, is refused with the command that does it:
// checked as a package, std fails on what only std may write.

package driver

import (
	"os"
	"path/filepath"
	"strings"

	"mk/internal/ast"
	"mk/internal/syntax"
)

// subjectMods are the modules mk fix rewrites: the std modules
// Config.StdTests selects, else the package's own modules (pkgMods).
func (s *Session) subjectMods() []*modNode {
	if s.cfg.StdTests != "" {
		if s.stdB == nil {
			return nil
		}
		return s.testModules()
	}
	return s.pkgMods()
}

// stdOSPath maps a std source path ("std/coll/heap.mk") to its file under
// Config.StdDir when the file belongs to a selected module and the
// overlay read it; else "".
func (s *Session) stdOSPath(path string, ov *overlay) string {
	rel, ok := strings.CutPrefix(path, "std/")
	if !ok || s.cfg.StdDir == "" || !stdSelects(s.cfg.StdTests, s.stdModuleAt(path, rel)) {
		return ""
	}
	p := filepath.Clean(filepath.Join(s.cfg.StdDir, filepath.FromSlash(rel)))
	if !ov.wasRead(p) {
		return ""
	}
	return p
}

// stdModuleAt is the module that reads the std file at path (rel under std): the
// one the last Check formed from it, whose name may be another than its
// directory's (std.sys is free/sys on a freestanding target), else the
// directory's.
func (s *Session) stdModuleAt(path, rel string) string {
	if s.stdB == nil {
		return stdModuleOf(rel)
	}
	if s.stdFiles.b != s.stdB {
		s.stdFiles.b, s.stdFiles.mod = s.stdB, map[string]string{}
		for _, m := range s.stdB.mods {
			for _, f := range m.files {
				if f.src != nil {
					s.stdFiles.mod[f.src.Path] = m.path
				}
			}
		}
	}
	if m, ok := s.stdFiles.mod[path]; ok {
		return m
	}
	return stdModuleOf(rel)
}

// stdModuleOf is the module path of a std-relative file: "coll/heap.mk"
// is std.coll, "sys/linux/io.mk" std.sys.linux, "pkg.mk" std.
func stdModuleOf(rel string) string {
	dir := filepath.ToSlash(filepath.Dir(filepath.FromSlash(rel)))
	if dir == "." || dir == "" {
		return "std"
	}
	return "std." + strings.ReplaceAll(dir, "/", ".")
}

// stdSelects reports whether --std=sel selects module path m: m itself,
// a module under it, or every module for "std".
func stdSelects(sel, m string) bool {
	return sel == "std" || m == sel || strings.HasPrefix(m, sel+".")
}

// StdPathHint is the usage error for a path of mk fix that names std: a module
// name, or a directory or file in a std tree. Any other path gives err back.
func StdPathHint(path string, err error) error {
	if path == "" {
		path = "."
	}
	if _, serr := os.Stat(path); serr != nil {
		if path == "std" || strings.HasPrefix(path, "std.") && !strings.HasSuffix(path, ".mk") {
			return usagef("%s is the standard library's: set MK_STD to its source directory and run mk fix --std %s", path, path)
		}
		return err
	}
	abs, aerr := filepath.Abs(path)
	if aerr != nil {
		return err
	}
	for dir := abs; ; dir = filepath.Dir(dir) {
		if raw, rerr := os.ReadFile(filepath.Join(dir, "pkg.mk")); rerr == nil {
			if !stdManifestText(string(raw)) {
				return err
			}
			rel, _ := filepath.Rel(dir, abs)
			if strings.HasSuffix(rel, ".mk") {
				rel = filepath.Dir(rel)
			}
			return usagef("%s is the standard library's: set MK_STD to %s and run mk fix --std %s", path, dir, stdModuleOf(filepath.ToSlash(rel)+"/x.mk"))
		}
		if filepath.Dir(dir) == dir {
			return err
		}
	}
}

// stdManifestText reports whether a manifest names its package std.
func stdManifestText(text string) bool {
	toks, _ := syntax.Lex(0, text)
	var sig []string
	for _, t := range toks {
		switch t.Kind {
		case ast.TokWhitespace, ast.TokNewline, ast.TokComment, ast.TokDocComment, ast.TokTerm:
		default:
			sig = append(sig, text[t.Start:t.End()])
		}
	}
	for i := 0; i+2 < len(sig); i++ {
		if sig[i] == "name" && sig[i+1] == ":" {
			return sig[i+2] == `"std"` // the package's own name comes first
		}
	}
	return false
}
