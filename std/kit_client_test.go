// Why: using a package from the tree can mask missing imports or files.
// What: copyKitClient and vendoredKitClient run a first-party client after
// installation, vendoring and relocation.
// How: keep a fresh compiler cache and an empty Kit directory for the
// second build. A returned checker can add an invalid caller to that copy.

package std

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// copyKitClient keeps generated source views, caches and logs out of a
// caller's package. These clients are single-module Mk programs.
func copyKitClient(t *testing.T, name string) string {
	t.Helper()
	src := filepath.Join("..", "tests", "programs", name)
	files, err := filepath.Glob(filepath.Join(src, "*.mk"))
	if err != nil || len(files) < 2 {
		t.Fatalf("client in %s: %v (%d files)", src, err, len(files))
	}
	dst := t.TempDir()
	for _, p := range files {
		b, err := os.ReadFile(p)
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dst, filepath.Base(p)), b, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	return dst
}

func vendoredKitClient(t *testing.T, name, pattern string, tests int) func(*testing.T, string, string) {
	t.Helper()
	repo, err := filepath.Abs("..")
	if err != nil {
		t.Fatal(err)
	}
	app := copyKitClient(t, "kit_"+name)
	manifest := filepath.Join(app, "pkg.mk")
	if err := os.WriteFile(manifest, []byte("const Package = pkg.Package(name: \"kit_client\", mk: \"0.14\")\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	kit := filepath.Join(repo, "kits")
	cache := t.TempDir()
	run := func(args ...string) string {
		t.Helper()
		log, code := mkCmdEnv(t, app, filepath.Join(repo, "std"), []string{"MK_KITS=" + kit, "MK_CACHE=" + cache}, args...)
		if code != 0 {
			t.Fatalf("mk %v exited %d\n%s", args, code, log)
		}
		return log
	}
	run("install", "--kit", name)
	run("check", "--offline", "--locked", ".")
	run("vendor")
	index, err := os.ReadFile(filepath.Join(app, "vendor", "index.txt"))
	if err != nil || !strings.Contains(string(index), "kit:"+name+" ") {
		t.Fatalf("vendor index %q (%v)", index, err)
	}
	other := filepath.Join(t.TempDir(), "offline")
	fsrCopyDir(t, app, other)
	app, kit, cache = other, t.TempDir(), t.TempDir()
	log := run("test", "--offline", "--locked", "--strict", "-j", "2", "--run", pattern, ".")
	if !strings.HasSuffix(strings.TrimSpace(log), fmt.Sprintf("%d passed, 0 failed", tests)) {
		t.Fatalf("missing %s checks\n%s", name, log)
	}
	return func(t *testing.T, src, want string) {
		t.Helper()
		if err := os.WriteFile(filepath.Join(app, "bad.mk"), []byte(src), 0o600); err != nil {
			t.Fatal(err)
		}
		log, code := mkCmdEnv(t, app, filepath.Join(repo, "std"), []string{"MK_KITS=" + kit, "MK_CACHE=" + cache}, "check", "-j", "2", "--locked", "--offline", ".")
		if code == 0 || !strings.Contains(log, want) || !strings.Contains(log, "bad.mk:") {
			t.Fatalf("expected %s in bad.mk, got status %d\n%s", want, code, log)
		}
	}
}
