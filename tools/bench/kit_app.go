// Why: real Dogfoods can use a Kit even when comparing only Mk compilers.
// What: a single-language row with one named first-party Kit and no other
// dependencies. Cross-language comparisons retain the one-package rule.
// How: accept only the literal manifests used by these applications. Pin
// resolution, cache inputs and revision reporting to that checkout.

package main

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
)

// Keep this smaller than the package language. A computed dependency,
// another package field (including a replacement) or a library that
// itself has dependencies needs a separate review of the measured work.
const (
	kitID  = `[a-z][a-z0-9_]*`
	kitBin = `pkg\.Bin\(name:"` + kitID + `",root:"src/` + kitID + `",subsystem:"console",?\)`
	kitDep = `pkg\.Dep\(name:"` + kitID + `",kit:"(` + kitID + `)",?\)`
)

var (
	kitProgramManifest = regexp.MustCompile(`^constPackage=pkg\.Package\(name:"` + kitID + `",bins:\[(?:` + kitBin + `,?)+\],deps:\[` + kitDep + `,?\],?\)$`)
	kitLibraryManifest = regexp.MustCompile(`^constPackage=pkg\.Package\(name:"(` + kitID + `)",mk:"[0-9]+\.[0-9]+",?\)$`)
	kitLayout          = regexp.MustCompile(`"[^"\r\n]*"|//[^\n]*|\s+`)
)

func literalKitManifest(dir string, pattern *regexp.Regexp, want string) error {
	path := filepath.Join(dir, "pkg.mk")
	b, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	// Preserve quoted bytes. Only surrounding layout and comments may vary.
	text := kitLayout.ReplaceAllStringFunc(string(b), func(s string) string {
		if s[0] == '"' {
			return s
		}
		return ""
	})
	m := pattern.FindStringSubmatch(text)
	if m == nil || m[1] != want {
		return fmt.Errorf("%s: want a literal manifest for the single Kit %q", path, want)
	}
	return nil
}

func checkKitApp(r *row, dir string) error {
	p := r.Package
	if p == nil || p.Kit == "" || len(r.Sources) != 1 || r.Sources["mk"] == "" || len(r.Variants) != 0 || r.Vendor != nil {
		return errors.New("a Kit needs one Mk-only application package without variants or vendored files")
	}
	if !strings.HasPrefix(p.Path, "Dogfoods/") || strings.Count(p.Path, "/") != 1 {
		return errors.New("a Kit application must name a Dogfoods package")
	}
	if err := literalKitManifest(dir, kitProgramManifest, p.Kit); err != nil {
		return err
	}
	if _, err := os.Lstat(filepath.Join(dir, "vendor")); !os.IsNotExist(err) {
		return errors.New("a Kit application cannot use a vendor directory")
	}
	app, err := filepath.Abs(dir)
	if err != nil {
		return err
	}
	p.kitDir = filepath.Join(filepath.Dir(filepath.Dir(app)), "kits", p.Kit)
	return literalKitManifest(p.kitDir, kitLibraryManifest, p.Kit)
}

func kitBuildEnv(env []string, root string) []string {
	return append(env, "MK_KITS="+root, "MK_COLLECTIONS=")
}
