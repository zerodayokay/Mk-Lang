// Why: scope tools must follow real moves and exits on cold and warm checks.
// What: lifetime, diagnostics, cleanup and extraction regression coverage.
// How: query one checked fixture and check every proposed edit in memory.

package driver

import (
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

const lifeProgram = `error Stop
Take(sys: &System, stock: &Mutex[int]): Canceled|WriteError|Stop!void {
    var g := try stock.Lock(sys.io)
    defer g.Unlock()
    x := g.Ref()
    if *x == 0 {
        return
    }
    try sys.Print("one")
    try sys.Print("two")
    try sys.Print("three")
    fail Stop
}
StopNow(): Stop!void {
    fail Stop
}
Paths(n: int): Stop!void {
    defer Wait()
    for i in 0..3 {
        {
            defer Done()
            onerr Wait()
            if i == n { continue }
            if n == 2 { break }
            if n == 3 { return }
            if n == 4 { fail Stop }
            try StopNow()
        }
    }
}
Wait() {
}
Done() {
}
Moved(sys: &System): Stop!void {
    a := Arena.New(sys.heap).Must()
    onerr a.Free()
    a.Free()
    fail Stop
}
Scoped(sys: &System, stock: &Mutex[int]): Canceled|WriteError!void {
    {
        var g := try stock.Lock(sys.io)
        defer g.Unlock()
        Wait()
    }
    try sys.Print("outside")
}
Loans() {
    a := 1
    b := 2
    var p := &a
    _ = *p
    p = &b
    _ = *p
    Done()
}
ArenaUse(sys: &System) {
    a := Arena.New(sys.heap).Must()
    defer a.Free()
    Done()
    Wait()
    Done()
}
Manual(sys: &System, m: &Mutex[int]): Canceled|WriteError!void {
    var g := try m.Lock(sys.io)
    _ = *g.Ref()
    Done()
    Wait()
    Done()
    g.Unlock()
    try sys.Print("done")
}
Join(sys: &System, m: &Mutex[int]): Canceled!void {
    var g := try m.Lock(sys.io)
    defer g.Unlock()
    scope s := sys.io.Scope() {
        s.go Done()
    }
}
Same[T](x: T): T {
    return x
}
`

func TestLifetimeTools(t *testing.T) {
	t.Parallel()
	dir := testPkg(t, map[string]string{"q.mk": lifeProgram})
	path := filepath.Join(dir, "q.mk")
	s, err := NewSession(Config{Root: path, KeepSyntax: true})
	if err != nil {
		t.Fatal(err)
	}
	res := s.Check()
	if len(res.Report.Diags) > 0 {
		t.Fatal(res.Report.Text(res.Sources))
	}
	ask := func(q string, args ...string) *QueryAnswer {
		t.Helper()
		a, err := s.QueryChecked(q, args)
		if err != nil || a == nil {
			t.Fatalf("%s %v: %v", q, args, err)
		}
		return a
	}
	if a := ask("cleanup-paths", "Same"); a.Lifetimes == nil {
		t.Fatal(a.Text())
	}
	a := ask("lifetimes", "Take", "6:8")
	if a.Lifetimes == nil {
		t.Fatal(a.Text())
	}
	r := a.Lifetimes
	if len(r.Pending) != 1 || r.Pending[0].Operation != "defer g.Unlock()" || !slices.ContainsFunc(r.Loans, func(l LifetimeLoan) bool { return l.Name == "x" && l.Place == "g" }) {
		t.Fatalf("snapshot %s", a.JSON())
	}
	if !strings.Contains(string(a.JSON()), "scope_exits") {
		t.Fatal("missing machine-readable exits")
	}
	if ask("lifetimes", "Take", "0").Found || ask("lifetimes", "Take", "6:100").Found || ask("lifetimes", "Take", "20").Found {
		t.Fatal("invalid location accepted")
	}
	for _, tt := range []struct{ at, want string }{{"53", "a"}, {"55", "b"}, {"56", ""}} {
		a := ask("lifetimes", "Loans", tt.at)
		if a.Lifetimes == nil {
			t.Fatal(a.Text())
		}
		var places []string
		for _, l := range a.Lifetimes.Loans {
			if l.Name == "p" {
				places = append(places, l.Place)
			}
		}
		if strings.Join(places, ",") != tt.want {
			t.Errorf("loans at %s: %s", tt.at, a.JSON())
		}
	}
	paths := ask("cleanup-paths", "Paths")
	if paths.Lifetimes == nil {
		t.Fatal(paths.Text())
	}
	got := map[string]string{}
	for _, p := range paths.Lifetimes.Paths {
		var ops []string
		for _, a := range p.Actions {
			ops = append(ops, a.Operation)
		}
		if len(ops) > 0 {
			got[p.Exit] += strings.Join(ops, ",") + ";"
		}
	}
	for k, want := range map[string]string{"normal": "defer Done();", "continue": "defer Done();", "break": "defer Done();", "return": "defer Done(),defer Wait();", "fail": "onerr Wait(),defer Done(),defer Wait();", "try": "onerr Wait(),defer Done(),defer Wait();"} {
		if !strings.Contains(got[k], want) {
			t.Errorf("%s: want %s in %v", k, want, got)
		}
	}
	afterMove := ask("lifetimes", "Moved", "39")
	if afterMove.Lifetimes == nil || len(afterMove.Lifetimes.Pending) != 0 || strings.Contains(afterMove.Text(), "a: Arena") {
		t.Errorf("moved resource %s", afterMove.JSON())
	}
	pkg := ask("lifetime-lints", ".")
	if pkg.Lifetimes == nil || len(pkg.Lifetimes.Diagnostics) != 7 || len(pkg.Lifetimes.Unavailable) > 0 {
		t.Errorf("package scan: %s", pkg.JSON())
	}
	moved := ask("cleanup-paths", "Moved")
	if moved.Lifetimes == nil || !slices.ContainsFunc(moved.Lifetimes.Paths, func(p CleanupPath) bool { return p.Exit == "fail" && len(p.Actions) == 0 && len(p.Skipped) == 1 }) {
		t.Errorf("moved guard %s", moved.JSON())
	}
	for _, tt := range []struct {
		name        string
		long, locks int
	}{{"Take", 1, 3}, {"Scoped", 0, 0}, {"ArenaUse", 1, 0}, {"Manual", 1, 0}, {"Join", 0, 1}} {
		a := ask("lifetime-lints", tt.name)
		if a.Lifetimes == nil {
			t.Fatal(a.Text())
		}
		long, locks := 0, 0
		for _, d := range a.Lifetimes.Diagnostics {
			switch d.Code {
			case "excessive-lifetime":
				long++
			case "lock-across-wait":
				locks++
			}
		}
		if long != tt.long || locks != tt.locks {
			t.Errorf("%s: %s", tt.name, a.Text())
		}
	}
	manual := ask("cleanup-paths", "Manual")
	if manual.Lifetimes == nil || !slices.ContainsFunc(manual.Lifetimes.Locals, func(x LifetimeLocal) bool {
		return x.Name == "g" && len(x.Moves) == 0 && len(x.Releases) == 1 && x.LastUse != nil && x.LastUse.Line == 67
	}) {
		t.Errorf("manual release: %s", manual.JSON())
	}
	joins := ask("cleanup-paths", "Join")
	if joins.Lifetimes == nil || !slices.ContainsFunc(joins.Lifetimes.Paths, func(p CleanupPath) bool { return len(p.Actions) == 1 && p.Actions[0].Kind == "join" }) {
		t.Errorf("missing join %s", joins.JSON())
	}
	outside := ask("lifetimes", "Scoped", "47")
	if outside.Lifetimes == nil || len(outside.Lifetimes.Pending) != 0 || strings.Contains(outside.Text(), "g: Guard") {
		t.Errorf("scope leak: %s", outside.JSON())
	}
	edit := ask("extract-scope", "Take", "3", "8")
	if edit.ScopeEdit == nil || !edit.ScopeEdit.EarlierCleanup || !strings.Contains(edit.ScopeEdit.Replacement, "        defer g.Unlock()") {
		t.Fatal(edit.Text())
	}
	for _, pair := range [][2]string{{"3", "5"}, {"4", "7"}, {"1", "6"}, {"3", "3"}} {
		if a := ask("extract-scope", "Take", pair[0], pair[1]); a.Found || a.ScopeEdit != nil {
			t.Errorf("unsafe edit %s", a.Text())
		}
	}
	if a := ask("extract-scope", "Moved", "37", "38"); a.Found {
		t.Fatal("onerr coverage changed")
	}
	if raw, err := os.ReadFile(path); err != nil || string(raw) != lifeProgram {
		t.Fatal("query changed source")
	}
	if !slices.Equal(ask("cleanup-paths", "Paths").JSON(), paths.JSON()) {
		t.Fatal("memoized answer changed")
	}
}
