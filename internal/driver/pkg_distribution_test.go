// Why: local library workflows (first-party kits/, named Odin-like
// collections, mk new --lib, local mk install, and single-file mode hints)
// must work offline while keeping pkg.mk, vendor/, replace, perimeter and
// seed behavior consistent.
//
// What: tests for kit dependencies, collection dependencies, CLI/env/manifest
// collection precedence, kit replacement, vendoring and relocation, mk new
// --lib, mk kits, mk install (path, kit, collection, --test), single-file
// context notes, and real kits/image offline checking.
//
// How: each test writes a small package tree with kits or collections beside
// it, drives a driver Session (Check, Tree, Why, Vendor, Install) or the
// cmd/mk-level helpers with the stand-in std, and compares diagnostics, tree
// lines, vendor/index.txt and pkg.mk. Nothing reaches the network.

package driver

import (
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

func copyDirAll(t *testing.T, src, dst string) {
	t.Helper()
	err := filepath.WalkDir(src, func(p string, d os.DirEntry, err error) error {
		if err != nil {
			return err
		}
		rel, err := filepath.Rel(src, p)
		if err != nil {
			return err
		}
		target := filepath.Join(dst, rel)
		if d.IsDir() {
			return os.MkdirAll(target, 0o755)
		}
		b, err := os.ReadFile(p)
		if err != nil {
			return err
		}
		return os.WriteFile(target, b, 0o644)
	})
	if err != nil {
		t.Fatal(err)
	}
}

func TestKit_OfflineDepTreeWhyPerimeterVendorReplace(t *testing.T) {
	t.Parallel()
	kits := writeTree(t, map[string]string{
		"web/pkg.mk": "const Package = pkg.Package(name: \"web\")\n",
		"web/web.mk": "export Greet(): str {\n    return \"hi from kit\"\n}\n",
	})
	ws := writeTree(t, map[string]string{
		"app/pkg.mk": "const Package = pkg.Package(\n" +
			"    name: \"app\",\n" +
			"    deps: [pkg.Dep(name: \"web\", kit: \"web\")],\n" +
			")\n",
		"app/src/main.mk":  "import web\n\nexport Run(): str {\n    return web.Greet()\n}\n",
		"local_web/pkg.mk": "const Package = pkg.Package(name: \"web\")\n",
		"local_web/web.mk": "export Greet(): str {\n    return \"hi from local\"\n}\n",
	})
	app := filepath.Join(ws, "app")
	std := fakeStd(t)
	cfg := Config{Root: app, StdDir: std, KitsDir: kits, Offline: true, Locked: true}

	s, err := NewSession(cfg)
	if err != nil {
		t.Fatal(err)
	}
	clean(t, s.Check())

	if _, err := os.Stat(filepath.Join(app, sumFile)); !os.IsNotExist(err) {
		t.Fatalf("kit dependency unexpectedly created %s", sumFile)
	}

	tree, err := cmdSession(t, cfg, app).Tree()
	if err != nil {
		t.Fatal(err)
	}
	if !slices.Contains(tree.Lines, "  web (kit:web)") {
		t.Errorf("tree = %q, want kit:web", tree.Lines)
	}

	for _, query := range []string{"web", "kit:web"} {
		why, err := cmdSession(t, cfg, app).Why(query)
		if err != nil || len(why.Lines) == 0 || !strings.Contains(why.Lines[0], "app -> web (kit:web)") {
			t.Errorf("why %q = %q (%v)", query, why.Lines, err)
		}
	}

	s2 := cmdSession(t, cfg, app)
	clean(t, s2.Check())
	perim := s2.perimeter()
	if len(perim) != 2 || perim[1].Source != "kit:web" || !perim[1].Granted {
		t.Errorf("perimeter = %+v", perim)
	}

	// Vendor and relocate app to a parent without kits/ or KitsDir.
	vr, err := cmdSession(t, cfg, app).Vendor()
	if err != nil {
		t.Fatal(err)
	}
	clean(t, vr.Result)
	idxBytes, err := os.ReadFile(filepath.Join(app, "vendor", vendorIndexFile))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(idxBytes), "kit:web - web_") {
		t.Errorf("vendor/index.txt missing kit:web entry:\n%s", idxBytes)
	}

	relocated := filepath.Join(t.TempDir(), "relocated")
	copyDirAll(t, app, relocated)
	// Ensure KitsDir is empty and Offline+Locked are active.
	relCfg := Config{Root: relocated, StdDir: std, Offline: true, Locked: true}
	rs, err := NewSession(relCfg)
	if err != nil {
		t.Fatal(err)
	}
	clean(t, rs.Check())

	// Root replace can redirect kit:web to a local path checkout.
	if err := os.WriteFile(filepath.Join(app, "pkg.mk"), []byte("const Package = pkg.Package(\n"+
		"    name: \"app\",\n"+
		"    deps: [pkg.Dep(name: \"web\", kit: \"web\")],\n"+
		"    replace: [pkg.Dep(name: \"kit:web\", path: \"../local_web\")],\n"+
		")\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	// Remove vendor/ so replace resolves ../local_web directly.
	_ = os.RemoveAll(filepath.Join(app, "vendor"))
	tree2, err := cmdSession(t, cfg, app).Tree()
	if err != nil {
		t.Fatal(err)
	}
	clean(t, tree2.Check)
	if !slices.Contains(tree2.Lines, "  web (../local_web)") {
		t.Errorf("replaced kit tree = %q, want ../local_web", tree2.Lines)
	}

	// Missing kit produces E0202 invalid.
	badApp := writeTree(t, map[string]string{
		"pkg.mk": "const Package = pkg.Package(\n    name: \"bad\",\n    deps: [pkg.Dep(name: \"nope\", kit: \"nope\")],\n)\n",
		"a.mk":   "export A(): int {\n    return 1\n}\n",
	})
	e0202(t, depCheck(t, badApp, Config{KitsDir: kits}), "invalid", "pkg.mk:")
}

func TestCollection_ManifestEnvCLIVendorAndErrors(t *testing.T) {
	ws := writeTree(t, map[string]string{
		"libs_manifest/units/pkg.mk":   "const Package = pkg.Package(name: \"units\")\n",
		"libs_manifest/units/units.mk": "export Tag(): int {\n    return 1\n}\n",
		"libs_env/sub/units/pkg.mk":    "const Package = pkg.Package(name: \"units\")\n",
		"libs_env/sub/units/units.mk":  "export Tag(): int {\n    return 2\n}\n",
		"libs_cli/units/pkg.mk":        "const Package = pkg.Package(name: \"units\")\n",
		"libs_cli/units/units.mk":      "export Tag(): int {\n    return 3\n}\n",
		"libs_cli/sub/units/pkg.mk":    "const Package = pkg.Package(name: \"units\")\n",
		"libs_cli/sub/units/units.mk":  "export Tag(): int {\n    return 4\n}\n",
		"app/pkg.mk": "const Package = pkg.Package(\n" +
			"    name: \"app\",\n" +
			"    collections: [pkg.Collection(name: \"team\", path: \"../libs_manifest\")],\n" +
			"    deps: [\n" +
			"        pkg.Dep(name: \"units\", collection: \"team\"),\n" +
			"        pkg.Dep(name: \"sub_units\", collection: \"team\", path: \"sub/units\"),\n" +
			"    ],\n" +
			")\n",
		"app/main.mk": "import units\nimport sub_units\n\nexport Sum(): int {\n    return units.Tag() + sub_units.Tag()\n}\n",
	})
	app := filepath.Join(ws, "app")
	std := fakeStd(t)

	// Without CLI/env override, manifest's libs_manifest lacks sub/units -> E0202.
	e0202(t, depCheck(t, app, Config{StdDir: std}), "invalid", "pkg.mk:")

	// MK_COLLECTIONS overrides manifest; Config.Collections overrides MK_COLLECTIONS.
	t.Setenv("MK_COLLECTIONS", "team="+filepath.Join(ws, "libs_env"))
	// libs_env lacks top-level units -> fails if CLI doesn't override.
	e0202(t, depCheck(t, app, Config{StdDir: std}), "invalid", "pkg.mk:")

	cfg := Config{
		Root:        app,
		StdDir:      std,
		Offline:     true,
		Locked:      true,
		Collections: map[string]string{"team": filepath.Join(ws, "libs_cli")},
	}
	s, err := NewSession(cfg)
	if err != nil {
		t.Fatal(err)
	}
	clean(t, s.Check())

	// Check vendor + relocation without libs_cli or MK_COLLECTIONS.
	t.Setenv("MK_COLLECTIONS", "")
	vr, err := cmdSession(t, cfg, app).Vendor()
	if err != nil {
		t.Fatal(err)
	}
	clean(t, vr.Result)
	idxBytes, _ := os.ReadFile(filepath.Join(app, "vendor", vendorIndexFile))
	if !strings.Contains(string(idxBytes), "team:units ") || !strings.Contains(string(idxBytes), "team:sub/units ") {
		t.Errorf("vendor/index.txt missing collection entries:\n%s", idxBytes)
	}

	relocated := filepath.Join(t.TempDir(), "relocated")
	copyDirAll(t, app, relocated)
	relCfg := Config{Root: relocated, StdDir: std, Offline: true, Locked: true}
	rs, err := NewSession(relCfg)
	if err != nil {
		t.Fatal(err)
	}
	clean(t, rs.Check())

	// Error cases: escaping path, unknown collection, duplicate collection, non-root note.
	for name, pkgMK := range map[string]string{
		"escape":  "const Package = pkg.Package(\n    name: \"e\",\n    collections: [pkg.Collection(name: \"team\", path: \".\")],\n    deps: [pkg.Dep(name: \"u\", collection: \"team\", path: \"../x\")],\n)\n",
		"unknown": "const Package = pkg.Package(\n    name: \"u\",\n    deps: [pkg.Dep(name: \"x\", collection: \"missing\")],\n)\n",
		"dup":     "const Package = pkg.Package(\n    name: \"d\",\n    collections: [pkg.Collection(name: \"team\", path: \".\"), pkg.Collection(name: \"team\", path: \".\")],\n)\n",
	} {
		t.Run(name, func(t *testing.T) {
			d := writeTree(t, map[string]string{
				"pkg.mk":  pkgMK,
				"main.mk": "export A(): int {\n    return 1\n}\n",
			})
			e0202(t, depCheck(t, d, Config{StdDir: std}), "invalid", "pkg.mk:")
		})
	}

	// Non-root manifest collections field emits a note and is ignored.
	nonRoot := writeTree(t, map[string]string{
		"app/pkg.mk":  "const Package = pkg.Package(\n    name: \"app\",\n    deps: [pkg.Dep(name: \"dep\", path: \"../dep\")],\n)\n",
		"app/main.mk": "import dep\n\nexport A(): int {\n    return dep.X()\n}\n",
		"dep/pkg.mk":  "const Package = pkg.Package(\n    name: \"dep\",\n    collections: [pkg.Collection(name: \"team\", path: \".\")],\n)\n",
		"dep/dep.mk":  "export X(): int {\n    return 1\n}\n",
	})
	r := depCheck(t, filepath.Join(nonRoot, "app"), Config{StdDir: std})
	clean(t, r)
	if !strings.Contains(strings.Join(r.Notes, "\n"), "collections is read in the root manifest only") {
		t.Errorf("notes = %q, want collections ignored note", r.Notes)
	}
}

func TestPkgCmd_LocalLibInstallKitsAndTestDep(t *testing.T) {
	t.Parallel()
	ws := t.TempDir()
	std := fakeStd(t)
	kits := writeTree(t, map[string]string{
		"web/README.md": "# web\n\nSmall offline web kit.\n",
		"web/pkg.mk":    "const Package = pkg.Package(name: \"web\")\n",
		"web/web.mk":    "export Ok(): int {\n    return 200\n}\n",
	})
	col := writeTree(t, map[string]string{
		"helpers/pkg.mk":     "const Package = pkg.Package(name: \"helpers\")\n",
		"helpers/helpers.mk": "export Check(): int {\n    return 1\n}\n",
	})

	// mk new --lib creates a clean library package.
	libDir, err := NewLibraryPackage(ws, "units", MinorOf(Release))
	if err != nil {
		t.Fatal(err)
	}
	clean(t, check(t, Config{Root: libDir, StdDir: std}))

	appDir, err := NewPackage(ws, "app", MinorOf(Release))
	if err != nil {
		t.Fatal(err)
	}
	cfg := Config{
		KitsDir:     kits,
		Offline:     true,
		Collections: map[string]string{"team": col},
	}

	// ListKits finds web even without seed/.
	kitList, err := ListKits(cfg)
	if err != nil {
		t.Fatal(err)
	}
	if len(kitList) != 1 || kitList[0].Name != "web" || kitList[0].Kind != "kit" || kitList[0].Summary != "Small offline web kit." {
		t.Errorf("ListKits = %+v", kitList)
	}

	// mk install ../units
	appCfg := cfg
	appCfg.Root = appDir
	s1, err := NewSession(appCfg)
	if err != nil {
		t.Fatal(err)
	}
	res1, err := s1.Install("../units", PkgOptions{})
	if err != nil {
		t.Fatal(err)
	}
	clean(t, res1.Check)
	if !slices.Contains(res1.Lines, "added units (../units)") {
		t.Errorf("install local path = %q", res1.Lines)
	}

	// mk install web (falls back to kits/ offline)
	s2, err := NewSession(appCfg)
	if err != nil {
		t.Fatal(err)
	}
	res2, err := s2.Install("web", PkgOptions{})
	if err != nil {
		t.Fatal(err)
	}
	clean(t, res2.Check)
	if !slices.Contains(res2.Lines, "added web (kit:web)") {
		t.Errorf("install kit = %q", res2.Lines)
	}

	// mk install --test team:helpers
	s3, err := NewSession(appCfg)
	if err != nil {
		t.Fatal(err)
	}
	res3, err := s3.Install("team:helpers", PkgOptions{Test: true})
	if err != nil {
		t.Fatal(err)
	}
	clean(t, res3.Check)
	if !slices.Contains(res3.Lines, "added helpers (team:helpers)") {
		t.Errorf("install collection test dep = %q", res3.Lines)
	}

	man, err := os.ReadFile(filepath.Join(appDir, "pkg.mk"))
	if err != nil {
		t.Fatal(err)
	}
	text := string(man)
	for _, want := range []string{
		`pkg.Dep(name: "units", path: "../units")`,
		`pkg.Dep(name: "web", kit: "web")`,
		`test_deps: [pkg.Dep(name: "helpers", collection: "team")]`,
	} {
		if !strings.Contains(text, want) {
			t.Errorf("pkg.mk missing %q:\n%s", want, text)
		}
	}
}

func TestSingleFileContextNote(t *testing.T) {
	t.Parallel()
	std := fakeStd(t)

	// Single-file inside a package failing with E0201 gets the package hint.
	pkg := writeTree(t, map[string]string{
		"pkg.mk":        "const Package = pkg.Package(name: \"app\", bins: [pkg.Bin(name: \"app\", root: \"src\")])\n",
		"src/main.mk":   "export Main(): int {\n    return Helper()\n}\n",
		"src/helper.mk": "Helper(): int {\n    return 7\n}\n",
	})
	r1 := check(t, Config{Root: filepath.Join(pkg, "src", "main.mk"), StdDir: std})
	if !strings.Contains(strings.Join(r1.Notes, "\n"), "single-file mode, which ignores pkg.mk") {
		t.Errorf("package single-file notes = %q", r1.Notes)
	}

	// Single-file beside sibling .mk without pkg.mk failing with E0201 gets directory hint.
	dir := writeTree(t, map[string]string{
		"main.mk":   "export Main(): int {\n    return Helper()\n}\n",
		"helper.mk": "Helper(): int {\n    return 7\n}\n",
	})
	r2 := check(t, Config{Root: filepath.Join(dir, "main.mk"), StdDir: std})
	if !strings.Contains(strings.Join(r2.Notes, "\n"), "ignores the other .mk files") {
		t.Errorf("directory single-file notes = %q", r2.Notes)
	}

	// Clean single-file check emits NO note.
	r3 := check(t, Config{Root: filepath.Join(dir, "helper.mk"), StdDir: std})
	clean(t, r3)
	if len(r3.Notes) != 0 {
		t.Errorf("clean single-file emitted unexpected notes = %q", r3.Notes)
	}
}

func TestKit_RealImageOffline(t *testing.T) {
	t.Parallel()
	kits, err := filepath.Abs(filepath.Join("..", "..", "kits"))
	if err != nil {
		t.Fatal(err)
	}
	if !hasManifest(filepath.Join(kits, "image")) {
		t.Skip("kits/image not present")
	}
	app := writeTree(t, map[string]string{
		"pkg.mk": "const Package = pkg.Package(\n" +
			"    name: \"imgconsumer\",\n" +
			"    bins: [pkg.Bin(name: \"imgconsumer\", root: \"src\", subsystem: \"console\")],\n" +
			"    deps: [pkg.Dep(name: \"image\", kit: \"image\")],\n" +
			")\n",
		"src/main.mk": "import image\n\n" +
			"export Main(sys: &System): WriteError!void {\n" +
			"    _ = image.Decode(sys.arena, \"\".AsBytes(), image.DefaultLimits) else {\n" +
			"        try sys.Print(\"checked\\n\", ())\n" +
			"        return\n" +
			"    }\n" +
			"}\n",
	})
	cfg := Config{Root: app, KitsDir: kits, Offline: true, Locked: true}
	s, err := NewSession(cfg)
	if err != nil {
		t.Fatal(err)
	}
	clean(t, s.Check())
}
