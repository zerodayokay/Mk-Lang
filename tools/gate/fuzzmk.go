// Why: Mk code has fuzz targets too (a `test` block that calls
// testing.Fuzz or testing.FuzzSys), and the gate runs them beside Go's.
//
// What: mkFuzzTargets, mkPackageDir, mkInputDigest, mkFuzzArgv, fuzzOneMk
// and mkAffected.
//
// How: each target runs as `go run ./cmd/mk test --fuzz=<test name>
// --fuzztime D <package dir>`. Its package is the nearest directory above
// the file holding a pkg.mk, else the file's own directory, named "./dir"
// like a Go package. A std module runs from std/ with --std so the runner
// sees std/testdata/fuzz. Its inputs digest is the SHA-256 of the package
// directory's files with the inputs digest of ./cmd/mk (the compiler and
// the embedded std), so -since last-fuzz refuzzes it when either changes.

package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io/fs"
	"math"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"sort"
	"strconv"
	"strings"
)

// mkCodeOnly blanks literal bodies and leaves the delimiters. Match the
// name's span there so even a test declaration in a string is ignored.
var mkTestBlock = regexp.MustCompile(`(?m)^\s*test\s+("""[^"]*"""|r?"[^"\n]*")`)

// mkFuzzCall is a call that registers a fuzz target.
var mkFuzzCall = regexp.MustCompile(`\btesting\s*\.\s*Fuzz(Sys)?\s*\(`)

// In std.testing the calls are local. Only fuzz_ blocks opt in there,
// since its ordinary tests also register callbacks that must never run.
var mkLocalFuzzCall = regexp.MustCompile(`\bFuzz(Sys)?\s*\(`)

// mkFuzzTargets are the Mk fuzz targets under root, in package then test
// order; testdata and dot directories are skipped, as for Go's, and so is
// tests/conformance.
func mkFuzzTargets(root string, selected func(string) bool) ([]fuzzTarget, error) {
	var out []fuzzTarget
	modules, err := stdFuzzModules(root)
	if err != nil {
		return nil, err
	}
	err = filepath.WalkDir(root, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() {
			if n := d.Name(); path != root && (strings.HasPrefix(n, ".") || n == "testdata") {
				return filepath.SkipDir
			}
			// tests/conformance's units are one-file checks judged by mk
			// corpus, not packages: a unit that calls testing.Fuzz is no
			// target.
			rel, err := filepath.Rel(root, path)
			if err != nil {
				return err
			}
			// std/pkg is checked in the manifest step. Neither it nor
			// the corpus prelude forms a test module in the std graph.
			switch filepath.ToSlash(rel) {
			case "tests/conformance", "std/pkg", "std/corpus":
				return filepath.SkipDir
			}
			return nil
		}
		if !strings.HasSuffix(path, ".mk") {
			return nil
		}
		b, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		if !bytes.Contains(b, []byte("Fuzz")) {
			return nil
		}
		dir := filepath.Dir(path)
		rel, err := filepath.Rel(root, dir)
		if err != nil {
			return err
		}
		pkg := normPkg(rel)
		// The root holds the manifest. Only freestanding builds form
		// std.free. Let the selections below decide its subdirectories.
		if pkg == "./std" || pkg == "./std/free" {
			return nil
		}
		call := mkFuzzCall
		mapped, controlled := modules[pkg]
		// std/pkg/pkg.mk declares the manifest types. Only std/pkg.mk is
		// a manifest. Keep source directories as selection and digest keys.
		if strings.HasPrefix(pkg, "./std/") {
			if controlled && mapped == "" || !selected("./std") && !selected(pkg) {
				return nil
			}
			// A selected module contains only files directly under its
			// directory. The ordinary module walk skips its whole tree.
			if !controlled {
				for parent := range modules {
					if strings.HasPrefix(pkg, parent+"/") {
						return nil
					}
				}
			}
			if pkg == "./std/testing" {
				call = mkLocalFuzzCall
			}
		} else {
			rel, err = filepath.Rel(root, mkPackageDir(root, dir))
			if err != nil {
				return err
			}
			pkg = normPkg(rel)
			if !selected(pkg) {
				return nil
			}
		}
		text := string(b)
		code := mkCodeOnly(text, false)
		if !call.MatchString(code) {
			return nil
		}
		for _, m := range mkTestBlock.FindAllStringSubmatchIndex(code, -1) {
			if !call.MatchString(mkBlockText(code[m[1]:])) {
				continue
			}
			// --fuzz takes the exact name recorded by check.strLit.
			raw := text[m[2]:m[3]]
			name, err := strconv.Unquote(raw)
			if err != nil {
				name = raw[1 : len(raw)-1]
			}
			if pkg == "./std/testing" && !strings.HasPrefix(name, "fuzz_") {
				continue
			}
			if name == "" {
				return fmt.Errorf("%s: an empty --fuzz name runs plain tests", path)
			}
			t := fuzzTarget{pkg: pkg, name: name, mk: true, mapped: mapped}
			if !slices.Contains(out, t) {
				out = append(out, t)
			}
		}
		return nil
	})
	sort.SliceStable(out, func(i, j int) bool { return out[i].pkg < out[j].pkg })
	return out, err
}

// mkPackageDir is the nearest directory from dir up to root holding a
// pkg.mk, else dir.
func mkPackageDir(root, dir string) string {
	for d := dir; len(d) >= len(root); d = filepath.Dir(d) {
		if _, err := os.Stat(filepath.Join(d, "pkg.mk")); err == nil {
			return d
		}
		if d == filepath.Dir(d) {
			break
		}
	}
	return dir
}

// mkBlockText is the body through its closing brace, with comments and
// literals already blanked by mkCodeOnly.
func mkBlockText(t string) string {
	depth := 0
	for i := 0; i < len(t); i++ {
		switch t[i] {
		case '{':
			depth++
		case '}':
			if depth--; depth == 0 {
				return t[:i+1]
			}
		}
	}
	return t
}

// mkDirDigest is the SHA-256 of the files under dir (relative slash paths
// and contents, in path order).
func mkDirDigest(dir string) (string, error) {
	var files []string
	err := filepath.WalkDir(dir, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() && path != dir && strings.HasPrefix(d.Name(), ".") {
			return filepath.SkipDir
		}
		if d.Type().IsRegular() {
			files = append(files, path)
		}
		return nil
	})
	if err != nil {
		return "", err
	}
	sort.Strings(files)
	h := sha256.New()
	for _, f := range files {
		b, err := os.ReadFile(f)
		if err != nil {
			return "", err
		}
		rel, _ := filepath.Rel(dir, f)
		s := sha256.Sum256(b)
		fmt.Fprintf(h, "%s\x00%s\n", filepath.ToSlash(rel), hex.EncodeToString(s[:]))
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

// mkInputDigest is a Mk fuzz package's inputs digest: its directory's
// files and ./cmd/mk's inputs digest. The latter includes ./std, which
// owns std/testdata/fuzz as well as the embedded sources.
func (g *gate) mkInputDigest(pkg string, digests map[string]string) (string, error) {
	own, err := mkDirDigest(filepath.Join(g.root, filepath.FromSlash(strings.TrimPrefix(pkg, "./"))))
	if err != nil {
		return "", err
	}
	mk, err := g.inputDigest("./cmd/mk", digests)
	if err != nil {
		return "", err
	}
	h := sha256.Sum256([]byte("mk " + own + " " + mk))
	return hex.EncodeToString(h[:]), nil
}

// mkFuzzArgv is the command that fuzzes Mk target t for the tier's time.
func (g *gate) mkFuzzArgv(t fuzzTarget) []string {
	args := []string{"test", "--strict", "--show-output", "--fuzz=" + t.name, "--fuzztime", g.fuzzTime.String()}
	if strings.HasPrefix(t.pkg, "./std/") {
		mod := t.mapped
		if mod == "" {
			mod = strings.ReplaceAll(strings.TrimPrefix(t.pkg, "./"), "/", ".")
		}
		args = append(args, "--std", mod)
		if g.mkExe == "" {
			return append([]string{g.goExe, "run", "../cmd/mk"}, args...)
		}
		return g.mkArgv(args...)
	}
	return g.mkArgv(append(args, t.pkg)...)
}

// mkSaved is the line mk test --fuzz prints for each failing input saved.
var mkSaved = regexp.MustCompile(`: saved (testdata/fuzz/.+)$`)

// --show-output includes the driver's final count even on success.
var mkCalls = regexp.MustCompile(`^fuzz: ([0-9]+) calls? in [^,]+, [0-9]+ failing runs?, [0-9]+ inputs? saved$`)

// fuzzOneMk fuzzes the Mk target t; a failing input saved (mk test's exit
// status 1) fails the step and names the input.
func (g *gate) fuzzOneMk(t fuzzTarget) bool {
	name := "fuzz " + t.pkg + " " + t.name
	s := g.newStep(name)
	r := &FuzzResult{Package: t.pkg, Target: t.name, FuzzTime: g.fuzzTime.String()}
	s.Fuzz = r
	var all []string
	sp := spec{argv: g.mkFuzzArgv(t), set: []string{"MK_GATE=1"}}
	corpus := filepath.Join(g.root, filepath.FromSlash(t.pkg))
	if strings.HasPrefix(t.pkg, "./std/") {
		sp.dir = filepath.Join(g.root, "std")
		corpus = sp.dir
	}
	code := g.exec(s, sp, func(l string) {
		line := strings.TrimSpace(l)
		if m := mkCalls.FindStringSubmatch(line); m != nil {
			// Several modules of a package may use the same test name.
			n, err := strconv.ParseInt(m[1], 10, 64)
			switch {
			case err != nil || n > math.MaxInt64-r.Execs:
				fail(s, "mk test --fuzz call count out of range")
			case n == 0:
				fail(s, "mk test --fuzz reported zero calls")
			default:
				r.Execs += n
			}
		}
		if m := mkSaved.FindStringSubmatch(line); m != nil && r.Crasher == "" {
			r.Crasher = filepath.Join(corpus, filepath.FromSlash(m[1]))
		}
		fmt.Printf("   %s\n", l)
		all = append(all, l)
		if len(all) > 400 {
			all = all[len(all)-200:]
		}
	})
	s.Output = tail(all, 60)
	switch {
	case r.Crasher != "":
		fail(s, "failing input saved to "+r.Crasher)
	case code != 0:
		fail(s, fmt.Sprintf("mk test --fuzz exit status %d", code))
	case r.Execs == 0:
		fail(s, "mk test --fuzz reported no calls")
	}
	return s.Status == "pass"
}

// mkAffected is the set of Mk fuzz packages with a changed file under
// their directory, or all of them when ./cmd/mk is affected.
func mkAffected(pkgs, changed []string, cmdAffected bool) map[string]bool {
	out := map[string]bool{}
	for _, p := range pkgs {
		dir := strings.TrimPrefix(p, "./")
		if cmdAffected || slices.ContainsFunc(changed, func(f string) bool { return dir == "." || strings.HasPrefix(f, dir+"/") }) {
			out[p] = true
		}
	}
	return out
}
