// Why: mk test reads a fuzz test's committed inputs from testdata/fuzz/
// under its working directory, so a harness that runs std's blocks from
// anywhere else runs fuzz_window_events and fuzz_textcase_bytes with no
// input, and the inputs kept because they once failed are never checked.
// std.text has no hosted-only test file selection and freestanding targets
// do not form std.testing, so the two text-case oracles must agree.
// What: TestFuzzSeeds_WindowEvents, TestFuzzSeeds_TextCaseBytes and
// TestFuzzSeeds_EcmaregexNode, which run each fuzz test over its committed
// inputs, and the blocks that share its checks by name (for
// fuzz_textcase_bytes, std.text's, since the target is std.testing's); and
// TestFuzzSeeds_WindowEventsPlanted, which plants a Dropped marker stamped
// with the pending event's time into ring.mk and requires a committed input
// to fail. TestTextCaseOracle_CopiesAgree compares the shared declarations.
// How: copies std (copyStd) or the kit and its testdata/fuzz/<test>/ into a
// temporary directory, runs mk test there with --show-output, and requires
// exit 0, a PASS line for every named block and exactly one `fuzz input`
// line per committed input, as the runner reads them (sorted, .report files
// skipped).

package std

import (
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strings"
	"testing"
)

// fsrSeeds is the committed inputs of a fuzz test under dir, in the order
// the runner reads them, failing t when one of want is missing.
func fsrSeeds(t *testing.T, dir string, want ...string) []string {
	t.Helper()
	ents, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	var seeds []string
	for _, e := range ents {
		if !e.IsDir() && !strings.HasSuffix(e.Name(), ".report") {
			seeds = append(seeds, e.Name())
		}
	}
	sort.Strings(seeds)
	for _, w := range want {
		if !slices.Contains(seeds, w) {
			t.Fatalf("%s holds no input %s", dir, w)
		}
	}
	return seeds
}

// fsrCopyDir copies the files under src to dst.
func fsrCopyDir(t *testing.T, src, dst string) {
	t.Helper()
	err := filepath.WalkDir(src, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		rel, err := filepath.Rel(src, p)
		if err != nil {
			return err
		}
		if d.IsDir() {
			return os.MkdirAll(filepath.Join(dst, rel), 0o755)
		}
		b, err := os.ReadFile(p)
		if err != nil {
			return err
		}
		return os.WriteFile(filepath.Join(dst, rel), b, 0o644)
	})
	if err != nil {
		t.Fatal(err)
	}
}

// fsrStd copies std with fixtures, and std/testdata/fuzz/<fuzz>, into a
// temporary root and returns the copied std directory.
func fsrStd(t *testing.T, fuzz string, fixtures map[string]string) string {
	t.Helper()
	stdDir := copyStd(t, t.TempDir(), fixtures)
	fsrCopyDir(t, filepath.Join("testdata", "fuzz", fuzz), filepath.Join(stdDir, "testdata", "fuzz", fuzz))
	return stdDir
}

// fsrCache is the environment giving the mk run beside dir its own cache.
func fsrCache(dir string) []string {
	return []string{"MK_CACHE=" + filepath.Join(filepath.Dir(dir), "cache")}
}

// fsrCheck requires out, mk test's output with --show-output, to pass with
// a PASS line for every block and fuzz's inputs exactly seeds.
func fsrCheck(t *testing.T, out string, status int, pkg, fuzz string, blocks, seeds []string) {
	t.Helper()
	if strings.Contains(out, "no usable LLVM") {
		t.Skipf("needs the LLVM toolchain: %s", out)
	}
	if status != 0 {
		t.Fatalf("mk test: exit %d\n%s", status, out)
	}
	for _, b := range append([]string{fuzz}, blocks...) {
		if !strings.Contains(out, "PASS "+pkg+" \""+b+"\"\n") {
			t.Errorf("no PASS line for %q\n%s", b, out)
		}
	}
	var got []string
	for _, l := range strings.Split(out, "\n") {
		if s, ok := strings.CutPrefix(strings.TrimSpace(l), "fuzz input "); ok {
			got = append(got, s)
		}
	}
	if strings.Join(got, "\n") != strings.Join(seeds, "\n") {
		t.Errorf("%s ran inputs %q, want the committed %q\n%s", fuzz, got, seeds, out)
	}
}

// TestFuzzSeeds_WindowEvents runs fuzz_window_events over its committed
// inputs and the other std.window blocks of its files by name.
func TestFuzzSeeds_WindowEvents(t *testing.T) {
	t.Parallel()
	const fuzz = "fuzz_window_events"
	seeds := fsrSeeds(t, filepath.Join("testdata", "fuzz", fuzz), "long-texts-burst", "stale-dropped-stamp")
	stdDir := fsrStd(t, fuzz, nil)
	out, status := mkCmdEnv(t, stdDir, stdDir, fsrCache(stdDir), "test", "--std=std.window", "--show-output")
	fsrCheck(t, out, status, "std.window", fuzz, []string{
		"seeded Poll and Next interleavings over hundreds of IME events keep each text, the order and the heap",
		"Accumulator.Drop puts a pending motion event before the Dropped marker it stamps",
		"an IME text whose copy could not be allocated is counted after older events, with its own stamp",
	}, seeds)
}

// TestFuzzSeeds_WindowEventsPlanted stamps the Dropped marker with the
// pending event's time, which can be earlier than events already delivered,
// and requires fuzz_window_events to fail on a committed input.
func TestFuzzSeeds_WindowEventsPlanted(t *testing.T) {
	t.Parallel()
	const fuzz = "fuzz_window_events"
	b, err := os.ReadFile(filepath.Join("window", "ring.mk"))
	if err != nil {
		t.Fatal(err)
	}
	src := strings.ReplaceAll(string(b), "\r\n", "\n")
	const fixed, planted = "at_nanos: self.dropped_at,\n        tag: TagDropped,", "at_nanos: self.pending.at_nanos,\n        tag: TagDropped,"
	if strings.Count(src, fixed) != 1 {
		t.Fatalf("window/ring.mk: %q is not found once", fixed)
	}
	stdDir := fsrStd(t, fuzz, map[string]string{"window/ring.mk": strings.Replace(src, fixed, planted, 1)})
	out, status := mkCmdEnv(t, stdDir, stdDir, fsrCache(stdDir), "test", "--std=std.window", "--run", fuzz)
	if strings.Contains(out, "no usable LLVM") {
		t.Skipf("needs the LLVM toolchain: %s", out)
	}
	// The input running when the block failed is the last one it names.
	last := ""
	for _, l := range strings.Split(out, "\n") {
		if s, ok := strings.CutPrefix(strings.TrimSpace(l), "fuzz input "); ok {
			last = s
		}
	}
	if status == 0 || !strings.Contains(out, "FAIL std.window \""+fuzz+"\"") || (last != "long-texts-burst" && last != "stale-dropped-stamp") {
		t.Fatalf("with the pending event's stamp planted, want %s to fail on long-texts-burst or stale-dropped-stamp; exit %d\n%s", fuzz, status, out)
	}
}

// TestFuzzSeeds_TextCaseBytes runs fuzz_textcase_bytes, std.testing's (its
// file says why), over its committed inputs, and the std.text blocks that
// run the same check on chosen texts by name.
func TestFuzzSeeds_TextCaseBytes(t *testing.T) {
	t.Parallel()
	const fuzz = "fuzz_textcase_bytes"
	seeds := fsrSeeds(t, filepath.Join("testdata", "fuzz", fuzz), "80f9940f904110b4", "994e8ecbccc2ad71", "be48ba820830cdd7")
	stdDir := fsrStd(t, fuzz, nil)
	out, status := mkCmdEnv(t, stdDir, stdDir, fsrCache(stdDir), "test", "--std=std.testing", "--run", fuzz, "--show-output")
	fsrCheck(t, out, status, "std.testing", fuzz, nil, seeds)
	out, status = mkCmdEnv(t, stdDir, stdDir, fsrCache(stdDir), "test", "--std=std.text", "--run", "a cased scalar", "--show-output")
	if status != 0 {
		t.Fatalf("mk test --std=std.text: exit %d\n%s", status, out)
	}
	for _, b := range []string{
		"a cased scalar at every offset of ASCII text up to 200 bytes long",
		"a cased scalar between ASCII runs maps into an arena holding stale bytes",
	} {
		if !strings.Contains(out, "PASS std.text \""+b+"\"\n") {
			t.Errorf("no PASS line for %q\n%s", b, out)
		}
	}
}

func TestTextCaseOracle_CopiesAgree(t *testing.T) {
	read := func(path string) string {
		t.Helper()
		b, err := FS.ReadFile(path)
		if err != nil {
			t.Fatal(err)
		}
		return strings.ReplaceAll(string(b), "\r\n", "\n")
	}
	text := read("text/tests_fuzz_textcase.mk")
	hosted := read("testing/tests_fuzz_textcase.mk")

	decl := func(src, start, end string) string {
		t.Helper()
		_, rest, found := strings.Cut(src, "\n"+start)
		body, _, closed := strings.Cut(rest, end)
		if !found || !closed {
			t.Fatalf("cannot find complete text-case declaration %q", start)
		}
		return body
	}
	differences := func(hosted string) []string {
		// The fuzz callback takes a System, and FoldCase is imported there.
		hosted = strings.Replace(hosted, "\nTcFzCheck(sys: &System, data: []u8)", "\nTcFzCheckIn(a: &Arena, data: []u8)", 1)
		hosted = strings.Replace(hosted, "TcFzSame(sys.arena, s, mode)", "TcFzSame(a, s, mode)", 1)
		hosted = strings.Replace(hosted, "return text.FoldCase(a, s)", "return FoldCase(a, s)", 1)

		var diff []string
		for _, name := range []string{"TcFzScalar", "TcFzMap", "TcFzValid", "TcFzSame", "TcFzCheckIn"} {
			if decl(text, name+"(", "\n}\n") != decl(hosted, name+"(", "\n}\n") {
				diff = append(diff, name)
			}
		}
		const dictionary = "const TcFzScalars"
		if decl(text, dictionary, "\n\n") != decl(hosted, dictionary, "\n\n") {
			diff = append(diff, "TcFzScalars")
		}
		return diff
	}
	if got := differences(hosted); len(got) != 0 {
		t.Errorf("std.text and std.testing text-case declarations differ: %v", got)
	}
	planted := strings.Replace(hosted, "c <= 0xF4", "c <= 0xF5", 1)
	if got := differences(planted); !slices.Equal(got, []string{"TcFzScalar"}) {
		t.Errorf("changed UTF-8 lead-byte bound: differences %v, want [TcFzScalar]", got)
	}
}

// TestFuzzSeeds_EcmaregexNode runs kits/ecmaregex's tests over a copy of the
// kit: fuzz_ecmaregex_node over its committed inputs (each checked against
// Node when Node is on PATH), the golden cases and the pair-start block.
func TestFuzzSeeds_EcmaregexNode(t *testing.T) {
	t.Parallel()
	const fuzz = "fuzz_ecmaregex_node"
	kit := filepath.Join("..", "kits", "ecmaregex")
	seeds := fsrSeeds(t, filepath.Join(kit, "testdata", "fuzz", fuzz), "k-name-without-groups", "pair-start-sticky", "pair-start-u")
	root := t.TempDir()
	dir := filepath.Join(root, "ecmaregex")
	fsrCopyDir(t, kit, dir)
	stdDir := ""
	if !mkIsInternal(t) {
		stdDir = copyStd(t, root, nil)
	}
	out, status := mkCmdEnv(t, dir, stdDir, fsrCache(dir), "test", "--show-output")
	fsrCheck(t, out, status, "main", fuzz, []string{
		"every golden case gives the result Node gave",
		"every entry point starts a u or v search from inside a pair at the pair",
	}, seeds)
}
