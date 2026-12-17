// Why: a fresh toolchain must install a first-party kit from the
// seed alone, with no network.
// What: TestFrameworksRow: `mk install image` in a new package with the network
// off, and an app built from it running against the installed kit.
// How: lays out a toolchain as a release does (bin/mk and seed/), points mk's
// proxies at a closed port, and keeps every cache under the test's
// temporary directory.

package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

// TestFrameworksRow checks the first-party seed offline: with the
// network disabled, `mk install image` in a new package adds the seeded version, and
// a program built from it runs and exercises the kit.
//
// The toolchain is laid out as a release lays it out, <tc>/bin/mk and
// <tc>/seed/, with an mk built from this tree and a seed built by `seed` from
// kits/image. The tag is served, so the test runs offline, by a synthetic git
// server under the reserved address example.com/mk-test/image; the server is
// closed before mk runs, and mk's proxies point at a closed port, so any
// fetch would fail. Every cache and home directory of the mk processes is
// under the test's temporary directory.
func TestFrameworksRow(t *testing.T) {
	if testing.Short() {
		t.Skip("builds mk and runs seeded kit app")
	}
	t.Parallel()
	repo, err := filepath.Abs(filepath.Join("..", ".."))
	if err != nil {
		t.Fatal(err)
	}
	root := t.TempDir()
	exe := ""
	if runtime.GOOS == "windows" {
		exe = ".exe"
	}

	// The toolchain: bin/mk.
	tc := filepath.Join(root, "tc")
	mk := filepath.Join(tc, "bin", "mk"+exe)
	if ext := os.Getenv("MK_TEST_EXE"); ext != "" {
		raw, err := os.ReadFile(ext)
		if err != nil {
			t.Fatal(err)
		}
		if err := os.MkdirAll(filepath.Dir(mk), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(mk, raw, 0o755); err != nil {
			t.Fatal(err)
		}
	} else {
		build := exec.Command(goTool(t), "build", "-o", mk, "./cmd/mk")
		build.Dir = repo
		build.Env = append(os.Environ(), "CGO_ENABLED=0")
		if b, err := build.CombinedOutput(); err != nil {
			t.Fatalf("go build ./cmd/mk: %v\n%s", err, b)
		}
	}

	// The seed: kits/image at the tag v0.1.0 of the synthetic repository.
	const version = "0.1.0"
	kits := filepath.Join(repo, "kits")
	tree, err := kitTree(filepath.Join(kits, "image"))
	if err != nil {
		t.Fatal(err)
	}
	files := map[string]string{}
	for _, f := range tree.Files {
		files[f.Path] = string(f.Data)
	}
	gs := newGitServer(t)
	gs.tag("mk-test/image", version, files)
	src := gs.source("mk-test/image")
	list := writeList(t, "# the release's first-party list\nimage "+src+" v"+version+"\n")
	seed := filepath.Join(tc, "seed")
	t.Cleanup(func() { makeWritable(seed) })
	es, err := buildSeed(seedJob{Kits: kits, List: list, Out: seed, Fetcher: seedFetcher(gs)})
	if err != nil {
		t.Fatal(err)
	}
	gs.srv.Close()
	seedLine := es[0].line()

	// mk's environment: no network, nothing of the user's.
	home := filepath.Join(root, "home")
	netrc := filepath.Join(home, "netrc")
	os.MkdirAll(home, 0o755)
	os.WriteFile(netrc, nil, 0o600)
	env := []string{}
	for _, kv := range os.Environ() {
		k, _, _ := strings.Cut(kv, "=")
		switch strings.ToUpper(k) {
		case "MK_CACHE", "MK_OFFLINE", "MK_STD", "LOCALAPPDATA", "HOME", "USERPROFILE", "XDG_CACHE_HOME", "NETRC",
			"HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "ALL_PROXY":
			continue
		}
		env = append(env, kv)
	}
	env = append(env,
		"MK_CACHE="+filepath.Join(root, "cache"),
		"LOCALAPPDATA="+filepath.Join(home, "lad"),
		"HOME="+home,
		"USERPROFILE="+home,
		"XDG_CACHE_HOME="+filepath.Join(home, "xdg"),
		"NETRC="+netrc,
		"HTTP_PROXY=http://127.0.0.1:1",
		"HTTPS_PROXY=http://127.0.0.1:1",
		"ALL_PROXY=http://127.0.0.1:1",
	)
	run := func(dir string, args ...string) string {
		t.Helper()
		cmd := exec.Command(mk, args...)
		cmd.Dir = dir
		cmd.Env = env
		b, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("mk %s: %v\n%s", strings.Join(args, " "), err, b)
		}
		return string(b)
	}

	// A new package; mk install image from the seed.
	run(root, "new", "app")
	app := filepath.Join(root, "app")
	out := run(app, "install", "image")
	if !strings.Contains(out, "added image ("+src+" v"+version+")") || strings.Contains(out, "needs a grant") {
		t.Errorf("mk install image printed (want the line added and no grant):\n%s", out)
	}
	man, _ := os.ReadFile(filepath.Join(app, "pkg.mk"))
	if !strings.Contains(string(man), `pkg.Dep(name: "image", source: "`+src+`", version: "`+version+`")`) {
		t.Errorf("pkg.mk after install:\n%s", man)
	}
	sum, _ := os.ReadFile(filepath.Join(app, "pkg.sum"))
	if want := src + " v" + version + " " + es[0].Commit + " " + es[0].Hash.String(); !strings.Contains(string(sum), want) {
		t.Errorf("pkg.sum %q, want the seed's line %q (seed: %s)", sum, want, seedLine)
	}

	// Build and run a consumer app against the installed image kit.
	mainSrc := `import image

export Main(sys: &System): WriteError!void {
    _ = image.Decode(sys.arena, "".AsBytes(), image.DefaultLimits) else {
        try sys.Print("image-kit-ok\n", ())
        return
    }
}
`
	if err := os.WriteFile(filepath.Join(app, "src", "main.mk"), []byte(mainSrc), 0o644); err != nil {
		t.Fatal(err)
	}
	run(app, "build", ".")
	bin := filepath.Join(app, "app"+exe)
	cmd := exec.Command(bin)
	cmd.Dir = app
	cmd.Env = env
	if b, err := cmd.CombinedOutput(); err != nil || strings.TrimSpace(string(b)) != "image-kit-ok" {
		t.Fatalf("run app: %v %q", err, b)
	}

	// The kit's own test blocks on a copy of the kit's tree.
	copyKit := filepath.Join(root, "kitcopy", "image")
	if err := tree.Write(copyKit); err != nil {
		t.Fatal(err)
	}
	if out := run(copyKit, "test", "."); !strings.Contains(out, " passed, 0 failed") {
		t.Errorf("mk test %s:\n%s", copyKit, out)
	}
}
