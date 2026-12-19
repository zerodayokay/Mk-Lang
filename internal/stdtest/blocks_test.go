// Why: one successful block can hide an omitted test or an entire missing
// module in the driver report.
// What: the expected standard library test blocks and their execution check.
// How: parse declarations independently of selection and compare names in
// both directions. Keep a minimum for each new value suite, even if its
// entire source file goes away.

package stdtest

import (
	"bytes"
	"fmt"
	"io/fs"
	"maps"
	"os"
	"path"
	"slices"
	"strconv"
	"strings"
	"testing"
	"testing/fstest"

	"mk/internal/ast"
	"mk/internal/driver"
	"mk/internal/source"
	"mk/internal/syntax"
)

var valueSuites = map[string]int{
	"ascii/tests_ascii.mk":     2,
	"binary/tests_binary.mk":   5,
	"decimal/tests_decimal.mk": 7,
	"time/tests_civil_date.mk": 4,
	"uuid/tests_uuid.mk":       6,
}

func stdBlocks(t *testing.T, root string) map[string][]string {
	t.Helper()
	blocks, err := readStdBlocks(os.DirFS(root), valueSuites)
	if err != nil {
		t.Fatal(err)
	}
	if len(blocks["std.core"]) == 0 {
		t.Fatal("no test blocks in std.core")
	}
	return blocks
}

// Tests also live next to implementation code, for example in sim/explore.mk.
// Accept blocks in any Mk file. Exclude the per-target sys directories and
// the modules covered by TestStdRuntimeTests.
func readStdBlocks(root fs.FS, minimum map[string]int) (map[string][]string, error) {
	blocks := map[string][]string{}
	counts := map[string]int{}
	err := fs.WalkDir(root, ".", func(p string, d fs.DirEntry, err error) error {
		if err != nil || d.IsDir() || !strings.HasSuffix(p, ".mk") {
			return err
		}
		dir := path.Dir(p)
		if dir == "." || strings.HasPrefix(dir, "sys/") {
			return nil
		}
		mod := "std." + strings.ReplaceAll(dir, "/", ".")
		if sel, ok := targetModuleDirs[dir]; ok {
			mod = sel
		}
		if slices.Contains(runtimeModules, mod) {
			return nil
		}
		data, err := fs.ReadFile(root, p)
		if err != nil || !bytes.Contains(data, []byte("test")) {
			return err
		}
		src := source.NewSourceMap().Add(p, data)
		f, ds := syntax.ParseFile(src, source.NewInterner(), syntax.Options{AllowBodiless: true})
		if len(ds) != 0 {
			return fmt.Errorf("%s: %v: %s", p, ds[0].Code, ds[0].Message)
		}
		for _, item := range f.Items {
			if block, ok := item.(*ast.TestItem); ok {
				raw := block.Name.Raw
				name, err := strconv.Unquote(raw)
				if err != nil { // as check.strLit for Mk escapes
					name = raw[1 : len(raw)-1]
				}
				blocks[mod] = append(blocks[mod], name)
				counts[p]++
			}
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	for _, p := range slices.Sorted(maps.Keys(minimum)) {
		if counts[p] < minimum[p] {
			return nil, fmt.Errorf("%s: found %d test blocks, want at least %d", p, counts[p], minimum[p])
		}
	}
	return blocks, nil
}

func matchStdBlocks(mod string, names []string, results []driver.TestCase) error {
	want := make(map[string]bool, len(names))
	for _, name := range names {
		if want[name] {
			return fmt.Errorf("%s: duplicate test block %q", mod, name)
		}
		want[name] = true
	}
	for _, tc := range results {
		if tc.Module != mod || !want[tc.Name] {
			return fmt.Errorf("--std=%s: unexpected or repeated block %s %q", mod, tc.Module, tc.Name)
		}
		delete(want, tc.Name)
	}
	if len(want) != 0 {
		return fmt.Errorf("%s: missing test blocks %q", mod, slices.Sorted(maps.Keys(want)))
	}
	return nil
}

func TestStdBlockInventory(t *testing.T) {
	mod := "std.ascii"
	const p = "ascii/tests_ascii.mk"
	minimum := map[string]int{p: 2}
	first := []byte("// test \"comment\" {}\ntest \"one\" {}\n")
	files := fstest.MapFS{
		"ascii/other.mk":         {Data: []byte("test \"third\" {}\n")},
		"rt/tests_rt.mk":         {Data: first},
		"sys/linux/tests_sys.mk": {Data: first},
	}
	for n := 0; n < 2; n++ {
		if _, err := readStdBlocks(files, minimum); err == nil || !strings.Contains(err.Error(), p) {
			t.Fatalf("suite with %d blocks: %v", n, err)
		}
		files[p] = &fstest.MapFile{Data: first}
	}
	files[p].Data = append(first, []byte("test \"two\" {}\n")...)
	blocks, err := readStdBlocks(files, minimum)
	if err != nil || len(blocks) != 1 || !slices.Equal(blocks[mod], []string{"third", "one", "two"}) {
		t.Fatalf("got blocks %v, error %v", blocks, err)
	}
}

func TestStdBlockReports(t *testing.T) {
	const mod = "std.binary"
	names := []string{"one", "two"}
	one, two := driver.TestCase{Module: mod, Name: "one"}, driver.TestCase{Module: mod, Name: "two"}
	if err := matchStdBlocks(mod, names, []driver.TestCase{two, one}); err != nil {
		t.Fatal(err)
	}
	for _, results := range [][]driver.TestCase{
		nil, {one}, {one, one}, {one, two, two},
		{one, {Module: "std.other", Name: "two"}},
		{one, {Module: mod, Name: "third"}},
	} {
		if matchStdBlocks(mod, names, results) == nil {
			t.Errorf("accepted incomplete or inconsistent results %v", results)
		}
	}
	if matchStdBlocks(mod, []string{"one", "one"}, []driver.TestCase{one}) == nil {
		t.Error("accepted a duplicate declaration")
	}
}
