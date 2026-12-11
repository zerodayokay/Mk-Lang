// Why: computed obligations must survive control flow and interface caching.
// What: effect subtyping, invalidation identity, and API change tests.
// How: check the same programs twice and exercise both positive and negative paths.

package driver

import (
	"path/filepath"
	"strings"
	"testing"
)

func TestCheckedEffectsAndValidity(t *testing.T) {
	const prefix = `struct Cursor {
    pos: int
}
Index(c: &Cursor): int valid_until c.Next { return c.pos }
Next(c: mut Cursor) invalidates c.Next { c.pos += 1 }
Wrap(c: mut Cursor) { Next(c) }
Read(c: &Cursor): int { return Index(c) }
collects Collect() {}
noalloc Leaf() {}
noalloc Apply(f: noalloc fn()) { f() }
struct Call {
    cb: noalloc fn()
}
`
	for _, tc := range []struct{ name, code, want string }{
		{"erased validity", "Run() {\n    f: fn(&Cursor): int = Index\n    _ = f\n}", "E0611"},
		{"nonreference", "Run(c: Cursor): int valid_until c.Next { return c.pos }", "E0611"},
		{"missing result", "Run(c: &Cursor) valid_until c.Next {}", "E0611"},
		{"stored", "noalloc Run(x: Call) { x.cb() }", ""},
		{"noalloc", "Run() { Apply(Leaf) }", ""},
		{"obligation", "Weak() {}\nRun() { Apply(Weak) }", "E0608"},
		{"field", "Weak() {}\nRun(): Call { return Call(cb: Weak) }", "E0608"},
		{"literal", "Run() { Apply(fn() { Collect() }) }", ""},
		{"literal violation", "Unknown(cb: fn()) { cb() }\nRun() { Apply(fn() { Unknown(Leaf) }) }", "E0610"},
		{"defer", "nocollect Run() { defer Collect() }", "E0610"},
		{"recursive", "nocollect Run(ok: bool) { if ok { Run(false) } else { Collect() } }", "E0610"},
		{"generic", "noalloc Run[T](x: T, cb: noalloc fn(T)) { cb(x) }", ""},
		{"literal collects", "Accept(f: nocollect fn()) { f() }\nRun() { Accept(fn() { Collect() }) }", "E0610"},
		{"checked overflow", "nopanic Inc(x: int): int { return x + 1 }", "E0610"},
		{"index dependent", `Run(c: mut Cursor, table: []int): int {
    x := table[Index(&*c)]
    Next(c)
    return x
}`, "E0611"},
		{"slice dependent", `Run(c: mut Cursor, table: []int): int {
    x := table[Index(&*c)..]
    Next(c)
    return x[0]
}`, "E0611"},
		{"different owner", `Run(a: mut Cursor, b: mut Cursor): int {
    v := Read(&*a)
    Wrap(b)
    return v
}`, ""},
		{"alias", `Run(a: mut Cursor): int {
    p := &*a
    v := Read(p)
    Wrap(a)
    return v
}`, "E0611"},
		{"indirect", `Run(a: mut Cursor, f: fn(mut Cursor)): int {
    v := Read(&*a)
    f(a)
    return v
}`, "E0611"},
		{"refresh", `Run(a: mut Cursor): int {
    var v := Read(&*a)
    Wrap(a)
    v = Read(&*a)
    return v
}`, ""},
		{"branch", `Run(a: mut Cursor, b: bool): int {
    v := Read(&*a) + 1
    if b { Wrap(a) }
    return v
}`, "E0611"},
		{"loop", `Run(a: mut Cursor, n: int): int {
    v := Read(&*a)
    var sum := 0
    for _ in 0..n {
        sum += v
        Wrap(a)
    }
    return sum
}`, "E0611"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := testPkg(t, map[string]string{"case.mk": prefix + tc.code + "\n"})
			for range 2 {
				r := check(t, Config{Root: filepath.Join(dir, "case.mk")})
				if tc.want == "" && ExitStatus(r.Report) != 0 || tc.want != "" && (len(r.Report.Diags) == 0 || r.Report.Diags[0].Diag.Code.String() != tc.want) {
					t.Fatal(diagLines(r))
				}
			}
		})
	}
}

func TestAPIDiffEffectGuarantees(t *testing.T) {
	a, b := "export Work() {}\n", "export noalloc Work() {}\n"
	if r := apiDiffFiles(t, b, a); r.ExitStatus() != 1 || !strings.Contains(r.Text(), "effects weakened") {
		t.Fatal(r.Text())
	}
	if r := apiDiffFiles(t, a, b); r.ExitStatus() != 0 || !strings.Contains(r.Text(), "effects strengthened") {
		t.Fatal(r.Text())
	}
}

func TestConsumerImpact(t *testing.T) {
	root := workspace(t, []string{pathDep("util", "../util")}, map[string]string{
		"next/pkg.mk":   depManifest("util"),
		"next/src/u.mk": "export Two(): bool { return true }\n",
	})
	cfg := Config{Root: filepath.Join(root, "app"), LazyStd: true}
	old := filepath.Join(root, "util")
	r, err := ConsumerImpact(cfg, old, filepath.Join(root, "next"), false)
	if err != nil || ExitStatus(r.Report) == 0 || !strings.Contains(string(r.ReportJSON()), "a.mk") {
		t.Fatal(err, string(r.ReportJSON()))
	}
	clean(t, check(t, cfg))
}
