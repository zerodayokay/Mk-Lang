// Why: single-file edits in large workspaces must skip reading untouched .mk
// files from disk on warm checks while never serving stale imports, token
// hashes, or C uses across racy mtimes, content edits, symlinks, or verify runs.
//
// What: unit tests for srcManifest (TestStatManifestSkipsUntouchedReads,
// TestStatManifestSingleFileCheck, TestStatManifestRacyWindowAndEdits,
// TestStatManifestCacheVerify, TestStatManifestSymlinkFallback).
//
// How: observes disk reads through TestHooks.onDiskRead, ages untouched files
// past the 2s racy window, and drives fake Store clocks to verify deterministic
// output, cache hit/miss behavior, symlink rejection, and MK_CACHE_VERIFY.

package driver

import (
	"bytes"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"mk/internal/cache"
	"mk/internal/source"
	"mk/internal/types"
)

func ageTreeFiles(t *testing.T, root string, ts time.Time) {
	t.Helper()
	err := filepath.WalkDir(root, func(p string, d os.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if !d.IsDir() {
			if cerr := os.Chtimes(p, ts, ts); cerr != nil {
				return cerr
			}
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
}

func recordReads(root string) (*[]string, func(string)) {
	var mu sync.Mutex
	var reads []string
	absRoot, _ := filepath.Abs(root)
	return &reads, func(p string) {
		rel := p
		if r, err := filepath.Rel(absRoot, p); err == nil {
			rel = filepath.ToSlash(r)
		}
		mu.Lock()
		reads = append(reads, rel)
		mu.Unlock()
	}
}

func statManifestTestFiles() map[string]string {
	return map[string]string{
		"pkg.mk": manifest(nil),
		"lib/a.mk": `export A(): int {
    return 10
}
`,
		"lib/b.mk": `import std.math

export B(x: f64): f64 {
    return math.Sin(x) + 1.0
}
`,
		"other/c.mk": `export C(): int {
    return 33
}
`,
		"app/main.mk": `import lib
import other

Main(): int {
    _ = lib.B(1.0)
    _ = lib.A()
    return other.C()
}
`,
	}
}

func TestStatManifestSkipsUntouchedReads(t *testing.T) {
	t.Parallel()
	files := statManifestTestFiles()
	root := writeTree(t, files)
	cacheDir := t.TempDir()
	now := time.Now()
	ageTreeFiles(t, root, now.Add(-10*time.Second))
	wantWarmRead := runtime.GOOS == "windows"

	reads, onRead := recordReads(root)
	cfg := Config{
		Root:         root,
		CacheDir:     cacheDir,
		Target:       types.X86_64Windows,
		BuildID:      source.HashString("test", "statman-1"),
		ReleaseFront: true,
		LazyStd:      true,
		TestHooks:    TestHooks{onDiskRead: onRead},
	}

	// Run 1 (cold): reads all package .mk files and populates srcManifest.
	cold := frontCheck(t, cfg)
	clean(t, cold)
	for _, want := range []string{"lib/a.mk", "lib/b.mk", "other/c.mk", "app/main.mk"} {
		if !slices.Contains(*reads, want) {
			t.Fatalf("cold reads %v missing %s", *reads, want)
		}
	}

	// Run 2 (warm, untouched): only a strong stamp can skip disk reads.
	*reads = nil
	warm := frontCheck(t, cfg)
	clean(t, warm)
	for _, untouched := range []string{"lib/a.mk", "lib/b.mk", "other/c.mk", "app/main.mk"} {
		if got := slices.Contains(*reads, untouched); got != wantWarmRead {
			t.Errorf("warm check read %s: %v, want %v (reads=%v)", untouched, got, wantWarmRead, *reads)
		}
	}
	if !bytes.Equal(jsonOf(t, cold), jsonOf(t, warm)) {
		t.Fatalf("warm JSON differs from cold JSON")
	}

	// Run 3 (single-file edit): edit only app/main.mk.
	*reads = nil
	editedMain := strings.Replace(files["app/main.mk"], "return other.C()", "return lib.A() + other.C()", 1)
	mainPath := filepath.Join(root, "app", "main.mk")
	if err := os.WriteFile(mainPath, []byte(editedMain), 0o644); err != nil {
		t.Fatal(err)
	}
	ts := now.Add(-8 * time.Second)
	if err := os.Chtimes(mainPath, ts, ts); err != nil {
		t.Fatal(err)
	}
	edit := frontCheck(t, cfg)
	clean(t, edit)
	if !slices.Contains(*reads, "app/main.mk") {
		t.Errorf("edited app/main.mk was not read (reads=%v)", *reads)
	}
	for _, untouched := range []string{"lib/a.mk", "lib/b.mk", "other/c.mk"} {
		if got := slices.Contains(*reads, untouched); got != wantWarmRead {
			t.Errorf("single-file edit read untouched %s: %v, want %v (reads=%v)", untouched, got, wantWarmRead, *reads)
		}
	}

	// Verify edited warm result equals a fresh cold build on an identical directory.
	coldCfg := cfg
	coldCfg.NoCache = true
	coldCfg.CacheDir = ""
	coldCfg.TestHooks.onDiskRead = nil
	fresh := frontCheck(t, coldCfg)
	clean(t, fresh)
	if !bytes.Equal(jsonOf(t, fresh), jsonOf(t, edit)) {
		t.Fatalf("edited warm JSON differs from cold JSON")
	}

	// Verify MK_CACHE_VERIFY=1 accepts the healthy stat manifest without errors.
	*reads = nil
	verifyCfg := cfg
	verifyCfg.CacheVerify = true
	ver := frontCheck(t, verifyCfg)
	clean(t, ver)
	if len(ver.Trace.FilesParsed) == 0 {
		t.Fatalf("verify run should re-parse files")
	}
	for _, f := range []string{"lib/a.mk", "lib/b.mk", "other/c.mk", "app/main.mk"} {
		if !slices.Contains(*reads, f) {
			t.Errorf("verify run did not read %s from disk", f)
		}
	}
}

func TestStatManifestSingleFileCheck(t *testing.T) {
	t.Parallel()
	dir := t.TempDir()
	filePath := filepath.Join(dir, "solo.mk")
	src := `import std.math

export Main(sys: &System): int {
    _ = math.Cos(1.0)
    return 7
}
`
	if err := os.WriteFile(filePath, []byte(src), 0o644); err != nil {
		t.Fatal(err)
	}
	past := time.Now().Add(-10 * time.Second)
	if err := os.Chtimes(filePath, past, past); err != nil {
		t.Fatal(err)
	}
	reads, onRead := recordReads(dir)
	cfg := Config{
		Root:         filePath,
		CacheDir:     t.TempDir(),
		Target:       types.X86_64Windows,
		BuildID:      source.HashString("test", "statman-solo"),
		ReleaseFront: true,
		LazyStd:      true,
		TestHooks:    TestHooks{onDiskRead: onRead},
	}
	clean(t, frontCheck(t, cfg))
	if !slices.Contains(*reads, "solo.mk") {
		t.Fatalf("cold single-file check did not read solo.mk (reads=%v)", *reads)
	}
	*reads = nil
	clean(t, frontCheck(t, cfg))
	if got, want := slices.Contains(*reads, "solo.mk"), runtime.GOOS == "windows"; got != want {
		t.Fatalf("warm single-file check read solo.mk: %v, want %v", got, want)
	}
}

func TestStatManifestRacyWindowAndEdits(t *testing.T) {
	t.Parallel()
	files := statManifestTestFiles()
	root := writeTree(t, files)
	cacheDir := t.TempDir()

	// Anchor file mtime within the 2s racyWindow relative to clock t0.
	t0 := time.Date(2026, 6, 1, 12, 0, 0, 0, time.UTC)
	ageTreeFiles(t, root, t0.Add(-10*time.Second))
	mainPath := filepath.Join(root, "app", "main.mk")
	racyTime := t0.Add(-500 * time.Millisecond)
	if err := os.Chtimes(mainPath, racyTime, racyTime); err != nil {
		t.Fatal(err)
	}

	curNow := t0
	reads, onRead := recordReads(root)
	cfg := Config{
		Root:         root,
		CacheDir:     cacheDir,
		Target:       types.X86_64Windows,
		BuildID:      source.HashString("test", "statman-racy"),
		ReleaseFront: true,
		LazyStd:      true,
		TestHooks: TestHooks{
			CacheNow:   func() time.Time { return curNow },
			onDiskRead: onRead,
		},
	}

	// Build 1 at t0: main.mk was written inside racyWindow -> Stamp is racy.
	clean(t, frontCheck(t, cfg))

	// Build 2 still at t0+100ms: main.mk must not trust the racy stamp.
	curNow = t0.Add(100 * time.Millisecond)
	*reads = nil
	clean(t, frontCheck(t, cfg))
	if !slices.Contains(*reads, "app/main.mk") {
		t.Fatalf("racy app/main.mk skipped disk read unexpectedly (reads=%v)", *reads)
	}
	if got, want := slices.Contains(*reads, "lib/a.mk"), runtime.GOOS == "windows"; got != want {
		t.Fatalf("aged lib/a.mk read: %v, want %v (reads=%v)", got, want, *reads)
	}

	// Advance the clock past the racy window so the next stamp can be trusted.
	curNow = t0.Add(10 * time.Second)
	*reads = nil
	clean(t, frontCheck(t, cfg))
	curNow = t0.Add(11 * time.Second)
	*reads = nil
	clean(t, frontCheck(t, cfg))
	if got, want := slices.Contains(*reads, "app/main.mk"), runtime.GOOS == "windows"; got != want {
		t.Fatalf("aged app/main.mk read: %v, want %v (reads=%v)", got, want, *reads)
	}

	// Same-length edit with updated mtime invalidates cleanly.
	sameLen := strings.Replace(files["lib/a.mk"], "return 10", "return 20", 1)
	if len(sameLen) != len(files["lib/a.mk"]) {
		t.Fatalf("test setup error: lengths differ")
	}
	aPath := filepath.Join(root, "lib", "a.mk")
	if err := os.WriteFile(aPath, []byte(sameLen), 0o644); err != nil {
		t.Fatal(err)
	}
	ts2 := t0.Add(-5 * time.Second)
	if err := os.Chtimes(aPath, ts2, ts2); err != nil {
		t.Fatal(err)
	}
	*reads = nil
	clean(t, frontCheck(t, cfg))
	if !slices.Contains(*reads, "lib/a.mk") {
		t.Fatalf("same-length content edit with different mtime did not re-read lib/a.mk")
	}
}

func TestStatManifestCacheVerifyMismatch(t *testing.T) {
	t.Parallel()
	files := statManifestTestFiles()
	root := writeTree(t, files)
	cacheDir := t.TempDir()
	ageTreeFiles(t, root, time.Now().Add(-10*time.Second))

	cfg := Config{
		Root:         root,
		CacheDir:     cacheDir,
		Target:       types.X86_64Windows,
		BuildID:      source.HashString("test", "statman-verify"),
		ReleaseFront: true,
		LazyStd:      true,
	}
	clean(t, frontCheck(t, cfg))

	// Tamper with stored srcManifest for root tree.
	st, err := cache.Open(cacheDir, cache.Options{})
	if err != nil {
		t.Fatal(err)
	}
	tree := diskTree(root, "", os.ReadFile)
	key := srcManifestKey(tree)
	if runtime.GOOS == "windows" {
		if _, ok, err := st.Get(cache.KindManifest, key); err != nil || ok {
			t.Fatalf("manifest without strong stamps: hit %v, error %v", ok, err)
		}
		return
	}
	man, err := func() (*srcManifest, error) {
		raw, ok, _ := st.Get(cache.KindManifest, key)
		if !ok {
			return nil, os.ErrNotExist
		}
		return decodeSrcManifest(key, raw)
	}()
	if err != nil {
		t.Fatalf("load srcManifest: %v", err)
	}
	en, ok := man.entries["lib/a.mk"]
	if !ok {
		t.Fatalf("missing lib/a.mk in srcManifest")
	}
	en.TokenHash[0] ^= 0xff
	man.entries["lib/a.mk"] = en
	if err := st.Put(cache.KindManifest, key, encodeSrcManifest(man)); err != nil {
		t.Fatal(err)
	}

	verifyCfg := cfg
	verifyCfg.CacheVerify = true
	r := frontCheck(t, verifyCfg)
	txt := r.Report.Text(r.Sources)
	if !strings.Contains(txt, "E0000") || !strings.Contains(txt, "stat manifest") {
		t.Fatalf("expected E0000 cache verify stat manifest diagnostic, got:\n%s", txt)
	}
}

func TestStatManifest_RejectsLegacyStampVersion(t *testing.T) {
	raw := encodeSrcManifest(&srcManifest{})
	raw[0] = 1
	if _, err := decodeSrcManifest(source.Hash{}, raw); err == nil {
		t.Fatal("accepted an earlier stat manifest version")
	}
}

func TestStatManifestSymlinkFallback(t *testing.T) {
	t.Parallel()
	targetDir := t.TempDir()
	realFile := filepath.Join(targetDir, "real.mk")
	if err := os.WriteFile(realFile, []byte("export S(): int { return 1 }\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	root := writeTree(t, map[string]string{
		"pkg.mk":      manifest(nil),
		"app/main.mk": "import sym\n\nMain(): int {\n    return sym.S()\n}\n",
	})
	symDir := filepath.Join(root, "sym")
	if err := os.MkdirAll(symDir, 0o755); err != nil {
		t.Fatal(err)
	}
	linkPath := filepath.Join(symDir, "s.mk")
	if err := os.Symlink(realFile, linkPath); err != nil {
		t.Skipf("symlink creation not permitted: %v", err)
	}
	past := time.Now().Add(-10 * time.Second)
	ageTreeFiles(t, root, past)
	if err := os.Chtimes(realFile, past, past); err != nil {
		t.Fatal(err)
	}

	// Note: mkFiles checks d.Type().IsRegular(), which rejects symlinks cleanly
	// without hiding target edits; verify StampOf explicitly rejects symlinks.
	lfi, err := os.Lstat(linkPath)
	if err != nil {
		t.Fatal(err)
	}
	if _, ok := cache.StampOf(lfi, time.Now(), time.Now()); ok {
		t.Fatalf("StampOf must return false for symlink FileInfo")
	}
}

func TestStatManifestStdDirSkipsReads(t *testing.T) {
	t.Parallel()
	stdDir, err := filepath.Abs(filepath.Join("..", "..", "std"))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(stdDir); err != nil {
		t.Skipf("std dir unavailable: %v", err)
	}
	files := statManifestTestFiles()
	// A successful effect check traverses direct calls, indirect calls and
	// panic sites. None of them need a source line until a witness is shown.
	files["lib/a.mk"] += `
noalloc Checked(ok: bool, notify: noalloc fn()) {
    Assert(ok)
    notify()
}
noalloc Wrap(ok: bool, notify: noalloc fn()) { Checked(ok, notify) }
`
	root := writeTree(t, files)
	cacheDir := t.TempDir()
	now := time.Now()
	ageTreeFiles(t, root, now.Add(-10*time.Second))

	var mu sync.Mutex
	var pkgReads, stdReads []string
	absRoot, _ := filepath.Abs(root)
	absStd, _ := filepath.Abs(stdDir)
	onRead := func(p string) {
		mu.Lock()
		if r, err := filepath.Rel(absStd, p); err == nil && !strings.HasPrefix(r, "..") {
			stdReads = append(stdReads, filepath.ToSlash(r))
		} else if r, err := filepath.Rel(absRoot, p); err == nil && !strings.HasPrefix(r, "..") {
			pkgReads = append(pkgReads, filepath.ToSlash(r))
		}
		mu.Unlock()
	}
	cfg := Config{
		Root:         root,
		StdDir:       stdDir,
		CacheDir:     cacheDir,
		Target:       types.X86_64Windows,
		BuildID:      source.HashString("test", "statman-stddir"),
		ReleaseFront: true,
		LazyStd:      true,
		TestHooks:    TestHooks{onDiskRead: onRead},
	}

	clean(t, frontCheck(t, cfg))
	if len(stdReads) == 0 || len(pkgReads) == 0 {
		t.Fatalf("cold expected reads (std=%d pkg=%d)", len(stdReads), len(pkgReads))
	}

	// A warm run skips reads of untouched files only on a strong stamp.
	mu.Lock()
	pkgReads = nil
	stdReads = nil
	mu.Unlock()
	clean(t, frontCheck(t, cfg))
	wantWarmRead := runtime.GOOS == "windows"
	readStdSource := slices.ContainsFunc(stdReads, func(p string) bool { return filepath.Base(p) != "pkg.mk" })
	if readStdSource != wantWarmRead {
		t.Errorf("warm check read std source: %v, want %v (reads=%v)", readStdSource, wantWarmRead, stdReads)
	}
	for _, untouched := range []string{"lib/a.mk", "lib/b.mk", "other/c.mk", "app/main.mk"} {
		if got := slices.Contains(pkgReads, untouched); got != wantWarmRead {
			t.Errorf("warm check read untouched %s: %v, want %v (reads=%v)", untouched, got, wantWarmRead, pkgReads)
		}
	}
}

// TestStatManifestDisabledUnderCustomReadFile checks that a caller-supplied
// Config.ReadFile (as mk fix, verifyFixes, and mk lsp use for in-memory
// overlays) neither trusts on-disk stat manifests nor writes overlay hashes
// into the on-disk manifest keyed by the untouched disk file's stamp.
func TestStatManifestDisabledUnderCustomReadFile(t *testing.T) {
	t.Parallel()
	files := statManifestTestFiles()
	root := writeTree(t, files)
	cacheDir := t.TempDir()
	ageTreeFiles(t, root, time.Now().Add(-10*time.Second))

	diskCfg := Config{
		Root:         root,
		CacheDir:     cacheDir,
		Target:       types.X86_64Windows,
		BuildID:      source.HashString("test", "statman-custom-readfile"),
		ReleaseFront: true,
		LazyStd:      true,
	}
	// Populate the disk stat manifest first.
	clean(t, frontCheck(t, diskCfg))

	mainPath, err := filepath.Abs(filepath.Join(root, "app", "main.mk"))
	if err != nil {
		t.Fatal(err)
	}
	var curMu sync.Mutex
	curMain := ""
	overlayCfg := diskCfg
	overlayCfg.ReadFile = func(p string) ([]byte, error) {
		if filepath.Clean(p) == filepath.Clean(mainPath) {
			curMu.Lock()
			s := curMain
			curMu.Unlock()
			return []byte(s), nil
		}
		return os.ReadFile(p)
	}

	// Step 1: longer overlay with a type error near the end of the file.
	curMain = "import lib\nimport other\n\nMain(): int {\n    // padding to push diagnostic offset past original length\n    x: int = \"bad\"\n    return x\n}\n"
	r1 := frontCheck(t, overlayCfg)
	if len(r1.Report.Diags) == 0 {
		t.Fatalf("overlay check 1: expected type error, got clean report (stale stat manifest hit?)")
	}

	// Step 2: shorter overlay with a different type error; must not replay step 1's
	// offsets against the shorter file (which would ICE with offset past end).
	curMain = "Main(): int {\n    return \"short\"\n}\n"
	r2 := frontCheck(t, overlayCfg)
	if len(r2.Report.Diags) == 0 {
		t.Fatalf("overlay check 2: expected type error, got clean report")
	}

	// Step 3: disk-backed verify run must still match the untouched disk files
	// cleanly (step 1/2 must not have poisoned KindManifest with overlay hashes).
	verifyCfg := diskCfg
	verifyCfg.CacheVerify = true
	clean(t, frontCheck(t, verifyCfg))
}
