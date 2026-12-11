// Why: a warm release build can revisit instance bodies even when it needs
// no new object code.
// What: TestCGBodyCensus_WarmRelease and the attribution and threshold tests.
// How: build two workloads in fresh sessions over private caches and count
// the work done on whole-build hits, pack hits and after a local body edit.

package driver

import (
	"bytes"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"

	"mk/internal/lower"
	"mk/internal/mir"
	"mk/internal/mono"
	"mk/internal/source"
	"mk/internal/types"
)

const cgBodyStdSource = `// Why: exercise substantial standard-library bodies in a release build.
// What: Main parses JSON and a URL, then hashes the results.
// How: combine digest bytes from the decoded string and serialized URL.

import std.hash
import std.json
import std.url

/// Parses JSON and a URL and combines their digest bytes.
export Main(sys: &System): json.Error|url.Error!int {
    value := try json.ParseDom(sys.arena, "\"some text\"")
    text := value.Str() else { return 0 }
    u := try url.Parse(sys.arena, "https://example.test/path?query=value", none)
    json_digest := hash.Sha256(text.AsBytes())
    url_digest := hash.Sha256(u.Href().AsBytes())
    return int(json_digest[0]) +% int(url_digest[0]) +% 11
}
`

// cgBodyManyModules builds a package whose app reaches every leaf. The
// functions have distinct bodies and take a runtime input, so collection
// cannot share them or leave them unvisited.
func cgBodyManyModules(n int) map[string]string {
	files := map[string]string{
		"pkg.mk": `// Why: describe the generated package's executable.
// What: Package declares the app bin.
// How: app is the root, with no external dependencies.

const Package = pkg.Package(
    name: "p",
    bins: [pkg.Bin(name: "app", root: "app", subsystem: "console")],
)
`,
	}
	var app, calls strings.Builder
	app.WriteString("// Why: make each leaf module reachable from the bin.\n" +
		"// What: Main combines the results of all leaves.\n" +
		"// How: pass the argument count to each leaf and add its result.\n\n")
	for i := 1; i < n; i++ {
		mod := fmt.Sprintf("leaf%03d", i)
		fmt.Fprintf(&app, "import %s\n", mod)
		fmt.Fprintf(&calls, "    total +%%= %s.Value(x)\n", mod)
		files[mod+"/value.mk"] = fmt.Sprintf(`// Why: give the bin a reachable body in this module.
// What: Value offsets the caller's input.
// How: use a module-specific literal and wrapping addition.

/// Returns x plus this module's offset, wrapping if needed.
export Value(x: int): int {
    return x +%% %d
}
`, i)
	}
	app.WriteString("\n/// Returns the wrapping sum of the leaves' values.\n" +
		"export Main(sys: &System): int {\n    x := sys.args.Len()\n    var total := 0\n")
	app.WriteString(calls.String())
	app.WriteString("    return total\n}\n")
	files["app/main.mk"] = app.String()
	return files
}

func TestCGBodyCensus_ManyModulesIsCanonical(t *testing.T) {
	for _, tc := range []struct {
		name    string
		modules int
	}{
		{"200-modules", 200},
		{"one-leaf", 2},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := writeTree(t, cgBodyManyModules(tc.modules))
			formatted, err := FormatPath(dir, FmtOptions{Check: true})
			if err != nil {
				t.Fatal(err)
			}
			for _, f := range formatted.Files {
				if f.Err != nil || f.Changed {
					t.Errorf("mk fmt --check: %s: changed=%v err=%v", f.Path, f.Changed, f.Err)
				}
			}

			s, err := NewSession(Config{Root: dir, Target: types.X86_64Windows, CacheDir: t.TempDir(), Jobs: 2})
			if err != nil {
				t.Fatal(err)
			}
			res, err := s.Fix(FixOptions{Canonical: true, DryRun: true})
			if err != nil {
				t.Fatal(err)
			}
			if res.Stopped != "clean" {
				t.Fatalf("mk fix stopped: %s\n%s", res.Stopped, res.Final.Report.Text(res.Final.Sources))
			}
			if len(res.Rounds) != 0 || len(res.Files) != 0 {
				var phases []string
				for _, round := range res.Rounds {
					phases = append(phases, round.Phase)
				}
				t.Errorf("mk fix --canonical --dry-run: rounds=%v would write %v", phases, res.Files)
			}
		})
	}
}

type cgBodyTotals struct {
	runs, rewritten int
}

type cgBodySample struct {
	cgBodyTotals
	inline, version, clean int
}

func (c cgBodyTotals) recommendation() string {
	if c.runs == 0 {
		return "no decision (no body visits)"
	}
	if 5*(c.runs-c.rewritten) >= 3*c.runs {
		return "identity-byte memo only"
	}
	return "body codec"
}

func (c cgBodyTotals) identity() string {
	if c.runs == 0 {
		return "n/a"
	}
	return fmt.Sprintf("%d/%d (%.3f)", c.runs-c.rewritten, c.runs, float64(c.runs-c.rewritten)/float64(c.runs))
}

func TestCGBodyCensus_IdentityThreshold(t *testing.T) {
	for _, tc := range []struct {
		name string
		cgBodyTotals
		want string
	}{
		{"below", cgBodyTotals{10000, 4001}, "body codec"},
		{"at", cgBodyTotals{5, 2}, "identity-byte memo only"},
		{"above", cgBodyTotals{10000, 3999}, "identity-byte memo only"},
		{"none", cgBodyTotals{}, "no decision (no body visits)"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if got := tc.recommendation(); got != tc.want {
				t.Errorf("recommendation = %q, want %q", got, tc.want)
			}
		})
	}
}

const cgBodyPassSource = `// Why: expose leaf inlining and loop versioning separately.
// What: Twice is a leaf, Inline calls it, and Sum has a checked reduction.
// How: use runtime parameters and keep the leaf in the caller's file.

Twice(n: int): int {
    return n + n
}

Inline(n: int): int {
    return Twice(n & 1023) +% n
}

Sum(xs: []i64, from: int): i64 {
    var total: i64 = 0
    for i in from..xs.Len() {
        total += xs[i]
    }
    return total
}

const CompileTime: int = Twice(3)
`

func TestCGBodyCensus_PassAttribution(t *testing.T) {
	root := filepath.Join(writeTree(t, map[string]string{"main.mk": cgBodyPassSource}), "main.mk")
	for _, target := range []types.Target{types.X86_64Windows, types.X86_64Linux, types.Aarch64Linux, types.X86_64Macos, types.Aarch64Macos} {
		t.Run(target.Name, func(t *testing.T) {
			var mu sync.Mutex
			var masks []cgBodyPass
			hooks := TestHooks{onCGBodyRewrite: func(pass cgBodyPass) {
				mu.Lock()
				masks = append(masks, pass)
				mu.Unlock()
			}}
			s, err := NewSession(Config{Root: root, Target: target, Profile: types.Release, NoCache: true, LazyStd: true, Jobs: 2, TestHooks: hooks})
			if err != nil {
				t.Fatal(err)
			}
			clean(t, s.Check())
			if v, ok := constValue(t, s, "main.CompileTime"); !ok || s.w.tab.ConstString(v) != "6" || len(masks) != 0 {
				t.Fatalf("compile-time evaluation: value=%v masks=%03b", v, masks)
			}
			w := s.w
			var roots []mono.Root
			for _, name := range []string{"Inline", "Sum"} {
				id, ok := w.items.ByKey(types.ItemKey("main", name))
				if !ok {
					t.Fatalf("missing %s", name)
				}
				roots = append(roots, mono.Root{Kind: mono.RootExport, Item: id})
			}
			in, ds := mono.Collect(w.sem5.monoEnv(w), roots, w.monoOptions())
			if len(ds) > 0 {
				t.Fatalf("collect: %s", ds[0].Message)
			}
			packOf := make([]int, len(in.List)) // put the same-file leaf in its caller's pack
			for _, tc := range []struct {
				name, fn string
				debug    bool
				want     cgBodyPass
			}{
				{"identity", "Twice", false, 0},
				{"inline-and-clean", "Inline", false, cgBodyInlineLeaves | cgBodyCleanMIR},
				{"debug-skips-inline", "Inline", true, 0},
				{"version-only", "Sum", false, cgBodyVersionLoops},
			} {
				t.Run(tc.name, func(t *testing.T) {
					index := slices.IndexFunc(in.List, func(inst mono.Instance) bool { return inst.Key.Text == "main."+tc.fn })
					if index < 0 || in.List[index].Body == nil {
						t.Fatalf("missing body for %s", tc.fn)
					}
					w.cfg.Debug = tc.debug
					masks = nil
					rewrites := w.packs.cgBodyRewritten.Load()
					before := in.List[index].Body
					after := w.codegenBody(in, index, packOf)
					if len(masks) > 1 || int64(len(masks)) != w.packs.cgBodyRewritten.Load()-rewrites || (before != after) != (len(masks) == 1) {
						t.Fatalf("rewrite and observation disagree: changed=%v masks=%03b", before != after, masks)
					}
					var mask cgBodyPass
					if len(masks) == 1 {
						mask = masks[0]
					}
					if mask != tc.want {
						t.Errorf("mask=%03b, want %03b", mask, tc.want)
					}
				})
			}
		})
	}
}

func TestCGBodyCensus_CleanupAndBypasses(t *testing.T) {
	for _, tc := range []struct {
		name    string
		profile types.Profile
		backend BackendMode
		want    []cgBodyPass
	}{
		{"dev-llvm", types.Dev, BackendLLVM, nil},
		{"dev-native", types.Dev, BackendNative, nil},
		{"release", types.Release, BackendLLVM, []cgBodyPass{cgBodyCleanMIR}},
		{"checked", types.Checked, BackendLLVM, []cgBodyPass{cgBodyCleanMIR}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var mu sync.Mutex
			var masks []cgBodyPass
			w := newWorld(Config{Profile: tc.profile, Backend: tc.backend, Jobs: 2, TestHooks: TestHooks{
				onCGBodyRewrite: func(pass cgBodyPass) {
					mu.Lock()
					masks = append(masks, pass)
					mu.Unlock()
				},
			}})
			w.sem5 = &semantics{lcfg: &lower.Config{Types: w.tab}}
			b := mir.NewBody(types.NoItem, source.Span{File: 1, End: 1}, types.Void)
			i := b.AddBlock(mir.OriginBody, mir.NoDefer)
			b.Blocks[i].Term = mir.Terminator{Kind: mir.TermReturn}
			i = b.AddBlock(mir.OriginBody, mir.NoDefer)
			b.Blocks[i].Term = mir.Terminator{Kind: mir.TermPanic, Panic: types.PanicBounds}
			in := &mono.Instances{List: []mono.Instance{{Body: b}, {Body: b, ShareOf: 1}, {}}}
			out := w.unitOf(in, nil, nil)
			if !slices.Equal(masks, tc.want) || w.packs.cgBodyRuns.Load() != int64(len(tc.want)) {
				t.Errorf("masks=%03b runs=%d, want masks=%03b runs=%d", masks, w.packs.cgBodyRuns.Load(), tc.want, len(tc.want))
			}
			if (out.Funcs[0].Body != b) != (len(tc.want) != 0) || out.Funcs[1].Body != nil || out.Funcs[2].Body != nil || len(b.Blocks) != 2 {
				t.Error("cleanup did not preserve the input bodies or handled the wrong entries")
			}
		})
	}
}

func TestCGBodyCensus_WarmRelease(t *testing.T) {
	if os.Getenv("MK_CENSUS") != "1" {
		t.Skip("set MK_CENSUS=1 to count the warm release workloads")
	}
	const modules = 200
	many := cgBodyManyModules(modules)
	tools := needTools(t)
	var pooled cgBodyTotals
	var below, atOrAbove bool
	for _, tc := range []struct {
		name          string
		files         map[string]string
		root          string
		edit          string
		before, after string
	}{
		{"std-heavy", map[string]string{"main.mk": cgBodyStdSource}, "main.mk", "main.mk", "+% 11", "+% 12"},
		{"200-modules", many, ".", "leaf001/value.mk", "+% 1", "+% 0"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := writeTree(t, tc.files)
			cfg := Config{Root: filepath.Join(dir, tc.root), Tools: tools, Target: types.X86_64Windows,
				Profile: types.Release, CacheDir: t.TempDir(), Jobs: 2,
				BuildID: source.HashString("test", "cgbody-census")}
			build := func(label string, packObserver bool) (processCountRun, cgBodySample) {
				t.Helper()
				var c cgBodySample
				var mu sync.Mutex
				observed := 0
				runCfg := cfg
				runCfg.TestHooks.onCGBodyRewrite = func(pass cgBodyPass) {
					if pass == 0 || pass & ^(cgBodyInlineLeaves|cgBodyVersionLoops|cgBodyCleanMIR) != 0 {
						t.Errorf("%s: invalid body rewrite mask %03b", label, pass)
					}
					mu.Lock()
					defer mu.Unlock()
					observed++
					if pass&cgBodyInlineLeaves != 0 {
						c.inline++
					}
					if pass&cgBodyVersionLoops != 0 {
						c.version++
					}
					if pass&cgBodyCleanMIR != 0 {
						c.clean++
					}
				}
				r := buildProcessCount(t, runCfg, true, packObserver)
				trace := r.r.Trace
				c.cgBodyTotals = cgBodyTotals{trace.CGBodyRuns, trace.CGBodyRewritten}
				if observed != c.rewritten || c.rewritten > c.runs {
					t.Fatalf("%s: invalid body counts %+v (hook observed %d distinct bodies)", label, c, observed)
				}
				t.Logf("%s: body-runs=%d rewritten=%d InlineLeaves=%d VersionLoops=%d CleanMIR=%d identity=%s packs-cached=%d emitted=%d compiled=%d linked=%v",
					label, c.runs, c.rewritten, c.inline, c.version, c.clean, c.identity(), len(trace.PacksFromCache), len(trace.PacksEmitted), len(trace.PacksCompiled), trace.Linked)
				return r, c
			}
			cold, coldCounts := build("cold", false)
			if coldCounts.runs == 0 || len(cold.r.Trace.PacksCompiled) == 0 {
				t.Fatal("cold build did not visit bodies and compile packs")
			}
			if tc.root == "." {
				for i := 1; i < modules; i++ {
					name := fmt.Sprintf("leaf%03d", i)
					if !slices.Contains(cold.r.Trace.ModulesResolved, name) {
						t.Fatalf("cold build did not resolve %s", name)
					}
				}
			}
			fast, fastCounts := build("whole-build hit", false)
			warm, warmCounts := build("pack-cache warm", true)
			if fastCounts != (cgBodySample{}) || warmCounts != coldCounts {
				t.Errorf("unexpected body counts: cold=%+v fast=%+v pack-warm=%+v", coldCounts, fastCounts, warmCounts)
			}
			if len(fast.counts) != 0 || len(warm.counts) != 0 || len(warm.r.Trace.PacksFromCache) == 0 ||
				!bytes.Equal(cold.exe, fast.exe) || !bytes.Equal(cold.exe, warm.exe) {
				t.Fatal("unchanged builds did not hit warm caches with identical executable bytes")
			}

			changed := strings.Replace(tc.files[tc.edit], tc.before, tc.after, 1)
			if changed == tc.files[tc.edit] {
				t.Fatal("no source edit was made")
			}
			if err := os.WriteFile(filepath.Join(dir, filepath.FromSlash(tc.edit)), []byte(changed), 0o644); err != nil {
				t.Fatal(err)
			}
			edit, editCounts := build("body edit on warm cache", false)
			tr := edit.r.Trace
			if editCounts.runs == 0 || len(tr.PacksFromCache) == 0 || len(tr.PacksCompiled) == 0 || bytes.Equal(cold.exe, edit.exe) {
				t.Fatal("edited build must revisit bodies, hit some packs, compile others and change the executable")
			}
			decision := editCounts.recommendation()
			t.Logf("body edit: body visits retained %d/%d vs cold, workload recommendation=%s", editCounts.runs, coldCounts.runs, decision)
			pooled.runs += editCounts.runs
			pooled.rewritten += editCounts.rewritten
			below = below || decision == "body codec"
			atOrAbove = atOrAbove || decision == "identity-byte memo only"
		})
	}
	if !t.Failed() {
		t.Logf("warm edits: straddle 0.6=%v", below && atOrAbove)
		t.Logf("recommendation: %s (run-weighted identity=%s; measurement only)", pooled.recommendation(), pooled.identity())
	}
}
