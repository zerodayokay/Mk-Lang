// Why: three real programs import a Kit and still need Mk-only measurements.
// What: the boundary between a single-language application and a std cell.
// How: use an alias, change one dependency and check both discovery and
// rebuild inputs. Keep the fixture independent of the evidence directory.

package main

import (
	"path/filepath"
	"strings"
	"testing"
)

const kitAppRow = `{"name":"probe","table":"app","package":{"path":"Dogfoods/one","kit":"words"},"kinds":{"mk":"kit"}}`
const kitProgram = `const Package = pkg.Package(
    name: "one",
    bins: [pkg.Bin(name: "one", root: "src/main", subsystem: "console")],
    deps: [pkg.Dep(name: "w", kit: "words")],
)`
const kitLibrary = `const Package = pkg.Package(name: "words", mk: "0.14")`

func kitRowFixture(t *testing.T) (string, string) {
	t.Helper()
	root := appRepo(t, map[string]string{
		"Dogfoods/one/pkg.mk":              kitProgram,
		"Dogfoods/one/src/main/main.mk":    "import w\n",
		"kits/words/pkg.mk":                kitLibrary,
		"kits/words/src/word.mk":           "export Word(): int { return 1 }\n",
		"tests/bench/app/probe/bench.json": kitAppRow,
		"tests/bench/app/probe/README.md":  "# probe\n",
		"tests/bench/app/probe/peer.go":    "// probe, Go\npackage main\n",
	})
	return root, filepath.Join(root, "tests", "bench", "app", "probe", "bench.json")
}

func TestAppKitRows(t *testing.T) {
	root, path := kitRowFixture(t)
	r, err := loadRow(path, "")
	if err != nil {
		t.Fatal(err)
	}
	if vs := appRowViolations(r); len(vs) > 0 {
		t.Fatal(vs)
	}
	mk := filepath.Join(root, "compiler.exe")
	writeFile(t, mk, "compiler")
	tc := &toolchain{Mk: mk, Work: t.TempDir(), versions: map[string]string{"mk": "test"}}
	c := column{Lang: "mk", ID: "mk"}
	cmd, err := tc.command(r, c, "out")
	if err != nil {
		t.Fatal(err)
	}
	if v, ok := envValue(cmd.Env, "MK_KITS"); !ok || v != filepath.Join(root, "kits") {
		t.Fatalf("build env %v", cmd.Env)
	}
	fingerprint := func() string {
		t.Helper()
		s, err := stamp(r, c, cmd)
		if err != nil {
			t.Fatal(err)
		}
		return s
	}
	a := fingerprint()
	writeFile(t, filepath.Join(root, "kits", "other", "other.mk"), "other")
	writeFile(t, filepath.Join(root, "kits", "words", "gen", "view.mk"), "view")
	if b := fingerprint(); a != b {
		t.Fatal("unrelated Kit or generated view invalidated the program")
	}
	writeFile(t, filepath.Join(root, "kits", "words", "src", "word.mk"), "export Word(): int { return 2 }\n")
	if b := fingerprint(); a == b {
		t.Fatal("changed Kit reused an old program")
	}
}

func TestAppKitLimits(t *testing.T) {
	for name, bad := range map[string]string{
		"std":        strings.Replace(kitAppRow, `"mk":"kit"`, `"mk":"std"`, 1),
		"unlabelled": strings.Replace(kitAppRow, `,"kit":"words"`, "", 1),
		"unlisted":   strings.Replace(kitAppRow, "words", "different", 1),
		"relative":   strings.Replace(kitAppRow, "words", "../words", 1),
		"twin":       strings.Replace(kitAppRow, `"kinds":{"mk":"kit"}`, `"sources":{"go":"peer.go"},"kinds":{"mk":"kit","go":"std"}`, 1),
		"variant":    strings.Replace(kitAppRow, `"table":"app"`, `"table":"app","variants":[{"name":"other"}]`, 1),
	} {
		t.Run(name, func(t *testing.T) {
			_, p := kitRowFixture(t)
			writeFile(t, p, bad)
			if _, err := loadRow(p, ""); err == nil {
				t.Fatalf("accepted %s", bad)
			}
		})
	}
	for _, tc := range []struct{ name, program, library string }{
		{"another alias", strings.Replace(kitProgram, `kit: "words"`, `kit: "other"`, 1), kitLibrary},
		{"second dep", strings.Replace(kitProgram, `deps: [`, `deps: [pkg.Dep(name: "q", kit: "x"),`, 1), kitLibrary},
		{"links after deps", strings.Replace(kitProgram, `)],`+"\n)", `)], links: [pkg.Link(name: "c")])`, 1), kitLibrary},
		{"indirect", kitProgram, strings.Replace(kitLibrary, `mk: "0.14"`, `deps: [pkg.Dep(name: "q", path: "../q")]`, 1)},
		{"foreign", kitProgram, strings.Replace(kitLibrary, `mk: "0.14"`, `c_sources: ["file.c"]`, 1)},
		{"space in Kit name", strings.Replace(kitProgram, "words", "wo rds", 1), kitLibrary},
		{"wrong name", kitProgram, strings.Replace(kitLibrary, "words", "other", 1)},
	} {
		t.Run(tc.name, func(t *testing.T) {
			root, p := kitRowFixture(t)
			writeFile(t, filepath.Join(root, "Dogfoods", "one", "pkg.mk"), tc.program)
			writeFile(t, filepath.Join(root, "kits", "words", "pkg.mk"), tc.library)
			if _, err := loadRow(p, ""); err == nil {
				t.Fatal("accepted a different package graph")
			}
		})
	}
}

func TestAppKitBuildCopy(t *testing.T) {
	root, path := kitRowFixture(t)
	r, err := loadRow(path, "")
	if err != nil {
		t.Fatal(err)
	}
	// A separate build root still uses this checkout's original Kit.
	s := newRealSetup(root, t.TempDir(), realProgram{Path: r.Package.Path, Kit: r.Package.Kit}, realMk{Path: "mk"}, "dev")
	for _, cmd := range []buildCmd{s.checkCmd(""), s.buildCmd("")} {
		if v, ok := envValue(cmd.Env, "MK_KITS"); !ok || v != filepath.Join(root, "kits") {
			t.Fatalf("copy lost Kit inputs: %v", cmd.Env)
		}
	}
	// An untracked local replacement must not change a published input.
	writeFile(t, filepath.Join(root, "Dogfoods", "one", "vendor", "placeholder"), "")
	if _, err := loadRow(path, ""); err == nil {
		t.Fatal("accepted a vendor override")
	}
}

func TestAppRealKitRows(t *testing.T) {
	root := repoRootForTest(t)
	for app, kit := range map[string]string{"cron": "config", "pack": "archive", "tracer": "geometry"} {
		r, err := loadRow(filepath.Join(root, "tests", "bench", "app", app, "bench.json"), "")
		if err != nil {
			t.Fatal(err)
		}
		if r.Package == nil || r.Kinds["mk"] != "kit" || r.Package.Kit != kit || len(r.Sources) != 1 {
			t.Errorf("%s missing single-language Kit fact", app)
		}
		if vs := appRowViolations(r); len(vs) > 0 {
			t.Fatal(vs)
		}
	}
}
