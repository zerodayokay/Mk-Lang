// Why: code generation runs in a caller's module, and must keep working
// without access to the toolchain's copy of a Kit.
// What: TestConfigKitClient installs config, vendors it and runs its
// typed client. Invalid declarations must fail at the generator.
// How: use a private package and cache, then relocate the vendored tree
// and point MK_KITS at an empty directory.

package std

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestConfigKitClient(t *testing.T) {
	repo, err := filepath.Abs("..")
	if err != nil {
		t.Fatal(err)
	}
	app := filepath.Join(t.TempDir(), "client")
	fsrCopyDir(t, filepath.Join(repo, "tests", "programs", "kit_config"), app)
	manifest := filepath.Join(app, "pkg.mk")
	if err := os.WriteFile(manifest, []byte("const Package = pkg.Package(name: \"config_client\", mk: \"0.14\")\n"), 0o600); err != nil {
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
	run("install", "--kit", "config")
	run("check", "--offline", "--locked", ".")
	run("vendor")
	index, err := os.ReadFile(filepath.Join(app, "vendor", "index.txt"))
	if err != nil || !strings.Contains(string(index), "kit:config ") {
		t.Fatalf("vendor index %q (%v)", index, err)
	}
	other := filepath.Join(t.TempDir(), "offline")
	fsrCopyDir(t, app, other)
	app, kit, cache = other, t.TempDir(), t.TempDir()
	log := run("test", "--offline", "--locked", "--strict", "-j", "2", "--run", "Config", ".")
	if !strings.Contains(log, "4 passed, 0 failed") {
		t.Fatalf("missing config checks\n%s", log)
	}
	for name, field := range map[string]string{
		"type":    "export port: []str",
		"bounds":  "/// config: range 12 8\n    export port: int",
		"rule":    "/// config: optional\n    export port: int",
		"empty":   "/// config: oneof\n    export port: str",
		"private": "port: int",
	} {
		t.Run(name, func(t *testing.T) {
			src := "import config\n\nstruct Bad {\n    " + field + "\n}\n\ngen config.Settings(Bad)\n"
			if err := os.WriteFile(filepath.Join(app, "bad.mk"), []byte(src), 0o600); err != nil {
				t.Fatal(err)
			}
			log, code := mkCmdEnv(t, app, filepath.Join(repo, "std"), []string{"MK_KITS=" + kit, "MK_CACHE=" + cache}, "check", "--locked", "--offline", ".")
			if code == 0 || !strings.Contains(log, "E0903") || !strings.Contains(log, "bad.mk:") {
				t.Fatalf("bad schema passed or reported a different error\n%s", log)
			}
		})
	}
}
