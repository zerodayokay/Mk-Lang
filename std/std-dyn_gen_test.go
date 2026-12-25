// Why: gen dyn.Of(I) (std/dyn/dyn.mk, ref.mk, erased/erased.mk) writes the
// dynamic form of an interface, and its output and refusals are public.
// What: the golden output, the E0903 refusals, the boxed type as a view,
// the kernel example of doc/examples.md in hosted form, and a warm cache.
// How: mk check over the real std, each command with its own cache
// (dynRoot), so tests run in parallel; native runs are std-dyn_native_test.go.

package std

import (
	"bytes"
	"context"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// dynRoot is one scratch directory with a copy of std and a cache of its
// own beside the work directory dir, where the program or package goes (a
// package root must not hold the std copy, or its directories would be
// the package's modules).
type dynRoot struct {
	dir, std, cache string
}

func newDynRoot(t *testing.T, fixtures map[string]string) *dynRoot {
	t.Helper()
	root := t.TempDir()
	return &dynRoot{dir: filepath.Join(root, "w"), std: copyStd(t, root, fixtures), cache: filepath.Join(root, "cache")}
}

func (r *dynRoot) write(t *testing.T, rel, text string) {
	t.Helper()
	p := filepath.Join(r.dir, filepath.FromSlash(rel))
	if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(p, []byte(text), 0o644); err != nil {
		t.Fatal(err)
	}
}

// mk runs mk with args in the root, MK_STD and MK_CACHE set, and returns
// its combined output and exit status.
func (r *dynRoot) mk(t *testing.T, args ...string) (string, int) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), mkTimeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, mkExe(t), args...)
	cmd.Dir = r.dir
	cmd.Env = append(os.Environ(), "MK_STD="+r.std, "MK_CACHE="+r.cache)
	var out bytes.Buffer
	cmd.Stdout, cmd.Stderr = &out, &out
	err := cmd.Run()
	if ctx.Err() != nil {
		t.Fatalf("mk %s: killed after %s\n%s", strings.Join(args, " "), mkTimeout, out.String())
	}
	status := 0
	if ee, ok := err.(*exec.ExitError); ok {
		status = ee.ExitCode()
	} else if err != nil {
		t.Fatal(err)
	}
	return strings.ReplaceAll(out.String(), "\r\n", "\n"), status
}

// dynCheck runs mk check on src as main.mk over a copy of std.
func dynCheck(t *testing.T, src string) (string, int) {
	t.Helper()
	r := newDynRoot(t, nil)
	r.write(t, "main.mk", src)
	return r.mk(t, "check", "main.mk")
}

// dynPkg is a package whose one bin's module, app, is src.
const dynPkg = `const Package = pkg.Package(
    name: "p",
    bins: [pkg.Bin(name: "app", root: "app", link_script: "", cpu: "", subsystem: "console")],
    deps: [],
    c_sources: [],
    c_imports: [],
    asm_sources: [],
    targets: [],
    unsafe_modules: [],
    links: [],
)
`

// dynView checks src as module app of a package and returns mk's output, its
// status, and the gen view (app/gen/x86_64-windows/gen.mk) without its
// header, trace and hash comment lines.
func dynView(t *testing.T, src string) (string, int, string) {
	t.Helper()
	r := newDynRoot(t, nil)
	r.write(t, "pkg.mk", dynPkg)
	r.write(t, "app/app.mk", src)
	out, status := r.mk(t, "check", "--target=x86_64-windows", ".")
	b, err := os.ReadFile(filepath.Join(r.dir, "app", "gen", "x86_64-windows", "gen.mk"))
	if err != nil {
		t.Fatalf("no gen view: %v\nmk check: exit %d\n%s", err, status, out)
	}
	var keep []string
	for _, l := range strings.Split(strings.ReplaceAll(string(b), "\r\n", "\n"), "\n") {
		if !strings.HasPrefix(l, "//") {
			keep = append(keep, l)
		}
	}
	return out, status, strings.TrimSpace(strings.Join(keep, "\n")) + "\n"
}

// kernelDevice is the interface and gen line of doc/examples.md's
// kernel, verbatim.
const kernelDevice = `import std.dyn

interface Device {
    Write(mut self, data: []u8): int
}

gen dyn.Of(Device)
`

// kernelGolden is what gen dyn.Of(Device) emits (the view struct, with the
// fn fields held in the record table).
const kernelGolden = `mut view struct DeviceDyn {
    obj: dyn.Ref
    table: (write: fn(mut dyn.Ref, []u8): int)
}

DeviceDyn.Of[T: Device](x: mut T): DeviceDyn from x {
    return DeviceDyn(obj: dyn.Ref.Of(x), table: (write: DeviceDyn.AdaptWrite[T]))
}

DeviceDyn.AdaptWrite[T: Device](obj: mut dyn.Ref, data: []u8): int {
    return obj.Mut[T]().Write(data)
}

impl Device for DeviceDyn {
    Write(mut self, data: []u8): int {
        f := self.table.write
        return f(mut self.obj, data)
    }
}
`

// storeIface covers every receiver and result form dyn.Of forwards (and,
// with more than one method, one table slot per line): &self
// and mut self, ?T, E!void with a two-error set, E!T, void, several
// parameters, and names whose snake_case has an acronym (ReadAt, HTTPGet,
// ID). Store is exported, so every generated item is.
const storeIface = `import std.dyn

export error Closed
export error Full(n: int)

export interface Store {
    Get(&self, key: str): ?int
    Put(mut self, key: str, value: int): Closed|Full!void
    Take(mut self, n: int, flags: u8): Closed!int
    Reset(mut self)
    ReadAt(&self, at: []u8, n: int): int
    HTTPGet(&self): str
    ID(&self): u64
}

gen dyn.Of(Store)
`

const storeGolden = `export mut view struct StoreDyn {
    obj: dyn.Ref
    table: (
        get: fn(&dyn.Ref, str): ?int,
        put: fn(mut dyn.Ref, str, int): Closed|Full!void,
        take: fn(mut dyn.Ref, int, u8): Closed!int,
        reset: fn(mut dyn.Ref),
        read_at: fn(&dyn.Ref, []u8, int): int,
        http_get: fn(&dyn.Ref): str,
        id: fn(&dyn.Ref): u64,
    )
}

export StoreDyn.Of[T: Store](x: mut T): StoreDyn from x {
    return StoreDyn(obj: dyn.Ref.Of(x), table: (
        get: StoreDyn.AdaptGet[T],
        put: StoreDyn.AdaptPut[T],
        take: StoreDyn.AdaptTake[T],
        reset: StoreDyn.AdaptReset[T],
        read_at: StoreDyn.AdaptReadAt[T],
        http_get: StoreDyn.AdaptHTTPGet[T],
        id: StoreDyn.AdaptID[T],
    ))
}

StoreDyn.AdaptGet[T: Store](obj: &dyn.Ref, key: str): ?int {
    return obj.Get[T]().Get(key)
}

StoreDyn.AdaptPut[T: Store](obj: mut dyn.Ref, key: str, value: int): Closed|Full!void {
    try obj.Mut[T]().Put(key, value)
}

StoreDyn.AdaptTake[T: Store](obj: mut dyn.Ref, n: int, flags: u8): Closed!int {
    return try obj.Mut[T]().Take(n, flags)
}

StoreDyn.AdaptReset[T: Store](obj: mut dyn.Ref) {
    obj.Mut[T]().Reset()
}

StoreDyn.AdaptReadAt[T: Store](obj: &dyn.Ref, at: []u8, n: int): int {
    return obj.Get[T]().ReadAt(at, n)
}

StoreDyn.AdaptHTTPGet[T: Store](obj: &dyn.Ref): str {
    return obj.Get[T]().HTTPGet()
}

StoreDyn.AdaptID[T: Store](obj: &dyn.Ref): u64 {
    return obj.Get[T]().ID()
}

impl Store for StoreDyn {
    Get(&self, key: str): ?int {
        f := self.table.get
        return f(&self.obj, key)
    }
    Put(mut self, key: str, value: int): Closed|Full!void {
        f := self.table.put
        try f(mut self.obj, key, value)
    }
    Take(mut self, n: int, flags: u8): Closed!int {
        f := self.table.take
        return try f(mut self.obj, n, flags)
    }
    Reset(mut self) {
        f := self.table.reset
        f(mut self.obj)
    }
    ReadAt(&self, at: []u8, n: int): int {
        f := self.table.read_at
        return f(&self.obj, at, n)
    }
    HTTPGet(&self): str {
        f := self.table.http_get
        return f(&self.obj)
    }
    ID(&self): u64 {
        f := self.table.id
        return f(&self.obj)
    }
}
`

// TestSTDDYN_Golden: gen dyn.Of over the kernel's Device and over Store
// prints exactly the golden text, and the output checks (stage 5) with no
// diagnostic: the view struct, Of over the adapters named as instance
// values, one adapter per method, and impl I for IDyn.
func TestSTDDYN_Golden(t *testing.T) {
	t.Parallel()
	for _, c := range []struct{ name, src, want string }{
		{"Device", kernelDevice + "\nexport Main(sys: &System) {\n}\n", kernelGolden},
		{"Store", storeIface + "\nexport Main(sys: &System) {\n}\n", storeGolden},
	} {
		t.Run(c.name, func(t *testing.T) {
			t.Parallel()
			out, status, view := dynView(t, c.src)
			if status != 0 {
				t.Fatalf("mk check: exit %d\n%s", status, out)
			}
			if view != c.want {
				t.Errorf("gen view:\n%s\nwant:\n%s", view, c.want)
			}
		})
	}
}

// uartDecl is a hosted stand-in for the kernel's Uart: it writes into a
// fixed buffer instead of a mapped register, so a test can read it back.
const uartDecl = `struct Uart {
    buf: [64]u8
    n: int
}

impl Device for Uart {
    Write(mut self, data: []u8): int {
        for b in data {
            if self.n < 64 {
                self.buf[self.n] = b
                self.n += 1
            }
        }
        return data.Len()
    }
}

struct Null {
    dropped: int
}

impl Device for Null {
    Write(mut self, data: []u8): int {
        self.dropped += data.Len()
        return 0
    }
}
`

// kernelHosted is doc/examples.md's kernel in hosted form: Device and its
// gen line verbatim, a Kernel struct holding a DeviceDyn, a syscall that
// writes through it, and the boxing in the entry with T inferred. The frame
// allocator and the trap entry are left out (they need std.free and naked
// functions), and so is a global `var State: atomic.Spin[?Kernel]`, which
// does not check: a DeviceDyn is not Share (E1002, its Ref's *u8).
// TestDyn_KernelGlobalNotShare pins that.
const kernelHosted = kernelDevice + "\n" + uartDecl + `
struct Kernel {
    console: DeviceDyn
    writes: int
}

Syscall(k: mut Kernel, num: u64, data: []u8): u64 {
    match num {
        1 {
            k.writes += 1
            return Cast[u64](k.console.Write(data))
        }
        _ {
            return Trunc[u64](-1)
        }
    }
}

Boot(uart: mut Uart): u64 {
    console := DeviceDyn.Of(uart)
    var k := Kernel(console: console, writes: 0)
    a := Syscall(mut k, 1, "hello".AsBytes())
    b := Syscall(mut k, 1, " kernel".AsBytes())
    if Syscall(mut k, 9, "".AsBytes()) != Trunc[u64](-1) {
        return 0
    }
    return a + b + Cast[u64](k.writes)
}
`

// TestSTDDYN_KernelChecks: the hosted kernel, two implementations behind
// one array of DeviceDyn, and a DeviceDyn passed where T: Device is wanted
// (impl Device for DeviceDyn) check with no diagnostic.
func TestSTDDYN_KernelChecks(t *testing.T) {
	t.Parallel()
	src := kernelHosted + `
Fan(u: mut Uart, z: mut Null): int {
    var ds := [DeviceDyn.Of(u), DeviceDyn.Of(z)]
    var total := 0
    for d in mut ds {
        total += d.Write("ab".AsBytes())
    }
    return total
}

Drive[T: Device](d: mut T): int {
    return d.Write("x".AsBytes())
}

Twice(u: mut Uart): int {
    var d := DeviceDyn.Of(u)
    return Drive(mut d)
}

export Main(sys: &System) {
    var u := Uart(buf: [0; 64], n: 0)
    var z := Null(dropped: 0)
    _ = Boot(mut u)
    _ = Fan(mut u, mut z)
    _ = Twice(mut u)
}
`
	if out, status := dynCheck(t, src); status != 0 || len(diagCodes(out)) != 0 {
		t.Fatalf("mk check: exit %d\n%s", status, out)
	}
}

// TestSTDDYN_ObjectHoldsLoan: a trait object with a lifetime. DeviceDyn.Of
// returns `DeviceDyn from x`, so the DeviceDyn holds the exclusive loan of
// what it boxes: returning one made from a local is E0603, and reading the
// object while the DeviceDyn is live is E0504. Once its last use is past,
// the object is free again (accept).
func TestSTDDYN_ObjectHoldsLoan(t *testing.T) {
	t.Parallel()
	base := kernelDevice + "\n" + uartDecl
	for _, c := range []struct{ name, body, want string }{
		{"escape", `
Leak(): DeviceDyn {
    var u := Uart(buf: [0; 64], n: 0)
    return DeviceDyn.Of(mut u)
}
`, "39 E0603"},
		{"live", `
Peek(u: mut Uart): int {
    var d := DeviceDyn.Of(u)
    k := u.n
    return d.Write("ab".AsBytes()) + k
}
`, "39 E0504"},
		{"accept", `
After(u: mut Uart): int {
    var d := DeviceDyn.Of(u)
    w := d.Write("ab".AsBytes())
    return w + u.n
}

Scoped(u: mut Uart): int {
    if u.n == 0 {
        var d := DeviceDyn.Of(u)
        _ = d.Write("a".AsBytes())
    }
    u.n += 1
    return u.n
}
`, ""},
	} {
		t.Run(c.name, func(t *testing.T) {
			t.Parallel()
			out, _ := dynCheck(t, base+c.body)
			if got := strings.Join(diagCodes(out), ","); got != c.want {
				t.Errorf("want %q, got %q\n%s", c.want, got, out)
			}
		})
	}
}

// TestSTDDYN_Refusals: every interface the reference's E0903 rows name, and
// the name collisions E0206 would otherwise report inside E0905, is one
// E0903 at the interface (the gen line's argument), naming dyn.Of, the
// generator and the gen line; never E0905, which would blame std.
func TestSTDDYN_Refusals(t *testing.T) {
	t.Parallel()
	for _, c := range []struct{ name, decl, msg string }{
		{"struct", "struct I {\n    x: int\n}", "dyn.Of: needs an interface"},
		{"empty", "interface I {\n}", "the interface has no method"},
		{"value", "interface I {\n    Close(self)\n}", "takes self by value"},
		{"static", "interface I {\n    Count(): int\n}", "has no receiver"},
		{"generic", "interface I {\n    Map[U](&self, u: U): int\n}", "has type parameters"},
		{"flow", "interface I {\n    Name(&self): str from self\n}", "declares a flow clause"},
		{"const", "interface I {\n    At(&self, const n: int): int\n}", "has a const parameter"},
		{"self-param", "interface I {\n    Same(&self, other: &Self): bool\n}", "mentions Self"},
		{"self-slice", "interface I {\n    Many(&self, xs: []Self): int\n}", "mentions Self"},
		{"self-result", "interface I {\n    Dup(&self): ?Self\n}", "mentions Self"},
		{"self-in-fn", "interface I {\n    Each(&self, g: fn(&Self): int): int\n}", "mentions Self"},
		{"of", "interface I {\n    Of(&self): int\n}", "is Of, Obj or Table or starts with Adapt"},
		{"obj", "interface I {\n    Obj(&self): int\n}", "is Of, Obj or Table or starts with Adapt"},
		{"table", "interface I {\n    Table(mut self)\n}", "is Of, Obj or Table or starts with Adapt"},
		{"adapt", "interface I {\n    AdaptWrite(&self): int\n}", "is Of, Obj or Table or starts with Adapt"},
		{"later", "interface I {\n    Ok(&self): int\n    Bad(self)\n}", "takes self by value"},
	} {
		t.Run(c.name, func(t *testing.T) {
			t.Parallel()
			out, _ := dynCheck(t, "import std.dyn\n\n"+c.decl+"\n\ngen dyn.Of(I)\n")
			if got := strings.Join(diagCodes(out), ","); got != "3 E0903" {
				t.Errorf("want one E0903 at the interface (line 3), got %q\n%s", got, out)
			}
			if !strings.Contains(out, c.msg) || !strings.Contains(out, "generator: dyn.Of") {
				t.Errorf("want %q from generator dyn.Of\n%s", c.msg, out)
			}
			if strings.Contains(out, "E0905") {
				t.Errorf("dyn.Of emitted invalid code:\n%s", out)
			}
		})
	}
	// The near misses are accepted: Object folds to neither obj nor of,
	// Adapter-free names pass, and Table_s is not Table.
	ok := "import std.dyn\n\ninterface I {\n    Object(&self): int\n    Ofs(&self): int\n    Tables(mut self)\n    Adap(&self): int\n}\n\ngen dyn.Of(I)\n"
	if out, status := dynCheck(t, ok); status != 0 || len(diagCodes(out)) != 0 {
		t.Errorf("near-miss names: exit %d\n%s", status, out)
	}
}

// TestSTDDYN_WarmCache: a second mk check of an edited program with the
// same cache gives the first one's verdict. The second run loads std.dyn
// from the cache through resolve's Session.Load, which rebuilds the
// module's own name for its quotes but no import binding, so the output
// must name nothing through an import of std.dyn (the quotes name
// `dyn.Ref`, the module's own name, which survives a cache load).
func TestSTDDYN_WarmCache(t *testing.T) {
	t.Parallel()
	t.Run("dyn", func(t *testing.T) {
		r := newDynRoot(t, nil)
		r.write(t, "main.mk", kernelDevice+"\nexport Main(sys: &System) {\n}\n")
		if out, status := r.mk(t, "check", "main.mk"); status != 0 {
			t.Fatalf("cold mk check: exit %d\n%s", status, out)
		}
		r.write(t, "main.mk", kernelDevice+"\nexport Main(sys: &System) {\n    _ = 1\n}\n")
		out, status := r.mk(t, "check", "main.mk")
		if status != 0 {
			t.Fatalf("warm mk check: exit %d\n%s", status, out)
		}
	})
	t.Run("sealed output", func(t *testing.T) {
		const emit = `export Make(g: mut Gen, seal: bool) {
    if seal {
        g.Seal()
    }
    slot := g.Ident("Slot")
    g.Emit(quote {
        export plain view struct $(slot) {
            table: &int
        }

        export $(slot).Read(&self): &int from self.table {
            return self.table
        }
    })
}
`
		for _, foreign := range []bool{false, true} {
			name := "local"
			if foreign {
				name = "importer"
			}
			t.Run(name, func(t *testing.T) {
				r := newDynRoot(t, nil)
				r.write(t, "pkg.mk", strings.Replace(dynPkg, "unsafe_modules: []", `unsafe_modules: ["gens"]`, 1))
				r.write(t, "gens/gens.mk", emit)
				from, slot := "app", "Slot"
				app := "export Main(sys: &System) {\n}\n\n"
				if foreign {
					from, slot = "lib", "lib.Slot"
					app = "import lib\n\n" + app
				}
				probe := "Probe(s: &" + slot + "): &int from s.table {\n    return s.Read()\n}\n"
				if !foreign {
					// A body read must be rechecked, not just its signature.
					probe = "Probe(s: &Slot): int {\n    return *s.table\n}\n"
				}
				r.write(t, "app/app.mk", app+probe)
				writeGen := func(seal string) {
					r.write(t, from+"/emit.mk", "import gens\n\ngen gens.Make("+seal+")\n")
				}
				writeGen("false")
				if out, status := r.mk(t, "check", "--json", "."); status != 0 {
					t.Fatalf("unsealed check: exit %d\n%s", status, out)
				}
				writeGen("true")
				cold, coldStatus := r.mk(t, "check", "--no-cache", "--json", ".")
				for _, phase := range []string{"seal edit", "repeat"} {
					warm, status := r.mk(t, "check", "--json", ".")
					if status != coldStatus || warm != cold {
						t.Errorf("%s: warm exit %d\n%s\ncold exit %d\n%s", phase, status, warm, coldStatus, cold)
					}
				}
				if coldStatus != 1 || strings.Count(cold, `"code":"E0204"`) != 1 ||
					!strings.Contains(cold, `"gen_line":"`+from+`/emit.mk:3:1"`) {
					t.Fatalf("sealed check: want one E0204 citing the gen line, exit %d\n%s", coldStatus, cold)
				}
			})
		}
	})
}

func TestSTDDYN_GenSealPermission(t *testing.T) {
	const emit = `/// Emits a function before and after requesting a seal.
export WithSeal(g: mut Gen) {
    g.Emit(quote {
        export BeforeSeal(): int {
            return 41
        }
    })
    g.Seal()
    g.Emit(quote {
        export AfterSeal(): int {
            return 1
        }
    })
}
`
	const forward = `import std.dyn

/// Calls another module's generator with the same handle.
export Forward(g: mut Gen) {
    dyn.WithSeal(g)
}
`
	const app = `
export Main(sys: &System) {
    Assert(BeforeSeal() + AfterSeal() == 42)
}
`
	r := newDynRoot(t, map[string]string{"dyn/seal_fixture.mk": emit})
	r.write(t, "gens/gens.mk", emit)
	r.write(t, "forward/forward.mk", forward)
	for _, tc := range []struct {
		name, grants, imp, call string
		want                    bool
	}{
		{"ordinary", "", "gens", "gens.WithSeal", false},
		{"invoking-module-granted", `"app"`, "gens", "gens.WithSeal", false},
		{"generator-granted", `"gens"`, "gens", "gens.WithSeal", true},
		{"std-generator", "", "std.dyn", "dyn.WithSeal", true},
		{"ungranted-forwarder", "", "forward", "forward.Forward", false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			r.write(t, "pkg.mk", strings.Replace(dynPkg, "unsafe_modules: []", "unsafe_modules: ["+tc.grants+"]", 1))
			src := "import " + tc.imp + "\n\ngen " + tc.call + "()\n"
			if tc.want {
				src += app
			} else {
				src += "\nexport Main(sys: &System) {\n}\n"
			}
			r.write(t, "app/app.mk", src)
			out, status := r.mk(t, "check", "--no-cache", ".")
			if tc.want {
				if status != 0 {
					t.Fatalf("authorized generator did not emit usable output, exit %d\n%s", status, out)
				}
				return
			}
			if status != 1 || !strings.Contains(out, "app/app.mk:3:1: E0903 ") ||
				!strings.Contains(out, "Gen.Seal requires a standard library generator or an unsafe_modules grant") ||
				!strings.Contains(out, "\n1 error\n") {
				t.Fatalf("want one E0903 at the gen line, exit %d\n%s", status, out)
			}
		})
	}
}

func TestGen_MultilineProvenanceTestIsSelectable(t *testing.T) {
	const name = "TestGen_MultilineOutputProvenance"
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	out, err := exec.CommandContext(t.Context(), exe, "-test.list", "^"+name+"$").CombinedOutput()
	if err != nil {
		t.Fatalf("list tests: %v\n%s", err, out)
	}
	if got := strings.TrimSpace(string(out)); got != name {
		t.Errorf("multiline output provenance test is listed as %q, want %q", got, name)
	}
}

func TestGen_MultilineOutputProvenance(t *testing.T) {
	r := newDynRoot(t, nil)
	r.write(t, "pkg.mk", strings.Replace(dynPkg, "unsafe_modules: []", `unsafe_modules: ["gens"]`, 1))
	r.write(t, "gens/gens.mk", `export Make(g: mut Gen) {
    g.Emit(quote {
        export
        struct Split {
            secret: int
        }

        export const Sum: int =
            40 + 2

        export struct Box {
            n: int
        }

        export Box.Get(&self): int
            requires self.n >=
                0
        {
            return self.n
        }
    })
    g.Seal()
    g.Emit(quote { export })
    g.Emit(quote {
        struct AcrossEmits {
            secret: int
        }
    })
}

export EmitUnsealed(g: mut Gen) {
    g.Emit(quote {
        export
        struct Unsealed {
            n: int
        }
    })
}
`)
	r.write(t, "app/app.mk", `import gens

gen gens.Make()
gen gens.EmitUnsealed()

export Main(sys: &System) {
}
`)
	out, status := r.mk(t, "query", "sig", "--member", "p", "--json", "--no-cache")
	if status != 0 {
		t.Fatalf("cold query: exit %d\n%s", status, out)
	}
	type entry struct {
		Name, Module, Gen string
		Generated         bool
	}
	var sigs struct {
		Items, Functions []entry
	}
	if err := json.Unmarshal([]byte(out), &sigs); err != nil {
		t.Fatalf("decode signatures: %v\n%s", err, out)
	}
	got := make(map[string]entry)
	for _, e := range append(sigs.Items, sigs.Functions...) {
		if e.Module == "app" {
			got[e.Name] = e
		}
	}
	for _, tc := range []struct{ name, gen string }{
		{"Box", "app/app.mk:3:1"},
		{"Split", "app/app.mk:3:1"},
		{"Sum", "app/app.mk:3:1"},
		{"Box.Get", "app/app.mk:3:1"},
		{"AcrossEmits", "app/app.mk:3:1"},
		{"Unsealed", "app/app.mk:4:1"},
	} {
		if e := got[tc.name]; !e.Generated || e.Gen != tc.gen {
			t.Errorf("%s: generated=%t gen=%q, want generated at %s", tc.name, e.Generated, e.Gen, tc.gen)
		}
	}
}

func TestGen_SealGrantRevoked(t *testing.T) {
	r := newDynRoot(t, nil)
	r.write(t, "pkg.mk", strings.Replace(dynPkg, "unsafe_modules: []", `unsafe_modules: ["gens"]`, 1))
	r.write(t, "gens/gens.mk", `export Make(g: mut Gen) {
    g.Seal()
    g.Emit(quote {
        export struct Slot {
            value: int
        }
    })
}
`)
	r.write(t, "app/app.mk", `import gens

gen gens.Make()

export Main(sys: &System) {
}
`)
	for _, phase := range []string{"populate", "warm with grant"} {
		if out, status := r.mk(t, "check", "."); status != 0 {
			t.Fatalf("%s: exit %d\n%s", phase, status, out)
		}
	}
	r.write(t, "pkg.mk", dynPkg)
	for _, tc := range []struct {
		name string
		args []string
	}{
		{"cold", []string{"check", "--no-cache", "."}},
		{"warm", []string{"check", "."}},
	} {
		out, status := r.mk(t, tc.args...)
		if status != 1 || !strings.Contains(out, "app/app.mk:3:1: E0903 ") ||
			!strings.Contains(out, "Gen.Seal requires a standard library generator or an unsafe_modules grant") ||
			!strings.Contains(out, "\n1 error\n") {
			t.Errorf("%s after revocation: want only E0903 at the gen line, exit %d\n%s", tc.name, status, out)
		}
	}
}

// TestSTDDYN_ErasedIsSealed: the parts of std.dyn's Ref a user module can
// reach are its four exported methods (Of, Mut, Get, Is): Ref's fields are private (a
// struct literal and a field read are refused), and a Ref is a view holding
// its source's exclusive loan.
func TestSTDDYN_ErasedIsSealed(t *testing.T) {
	t.Parallel()
	for _, c := range []struct{ name, body, want string }{
		{"read-p", "Peek(r: &dyn.Ref): *u8 {\n    return r.p\n}\n", "E0204"},
		{"literal", "Forge(p: *u8): dyn.Ref {\n    return dyn.Ref(p: p, key: 0)\n}\n", "E0204"},
		{"loan", "Hold(): bool {\n    var x := 1\n    var r := dyn.Ref.Of(mut x)\n    x += 1\n    return r.Is[int]()\n}\n", "E0504"},
		{"ok", "Is(): bool {\n    var x := 1\n    r := dyn.Ref.Of(mut x)\n    return r.Is[int]() && !r.Is[u8]()\n}\n", ""},
	} {
		t.Run(c.name, func(t *testing.T) {
			t.Parallel()
			out, _ := dynCheck(t, "import std.dyn\n\n"+c.body)
			codes := diagCodes(out)
			if c.want == "" {
				if len(codes) != 0 {
					t.Errorf("want no diagnostic\n%s", out)
				}
				return
			}
			found := false
			for _, code := range codes {
				found = found || strings.HasSuffix(code, " "+c.want)
			}
			if !found {
				t.Errorf("want %s, got %v\n%s", c.want, codes, out)
			}
		})
	}
}

const sharedStoreIface = `import std.dyn

export error Missing

export interface ReadStore {
    Get(&self, key: str): Missing!int
    Name(&self): str
    ID(&self): u64
}

gen dyn.OfShared(ReadStore)
`

const sharedStoreGolden = `export plain view struct ReadStoreDynShared {
    obj: dyn.SharedRef
    table: (
        get: fn(&dyn.SharedRef, str): Missing!int,
        name: fn(&dyn.SharedRef): str,
        id: fn(&dyn.SharedRef): u64,
    )
}

export ReadStoreDynShared.Of[T: ReadStore + Share](x: &T): ReadStoreDynShared from x {
    return ReadStoreDynShared(obj: dyn.SharedRef.Of(x), table: (
        get: ReadStoreDynShared.AdaptGet[T],
        name: ReadStoreDynShared.AdaptName[T],
        id: ReadStoreDynShared.AdaptID[T],
    ))
}

ReadStoreDynShared.AdaptGet[T: ReadStore](obj: &dyn.SharedRef, key: str): Missing!int {
    return try obj.Get[T]().Get(key)
}

ReadStoreDynShared.AdaptName[T: ReadStore](obj: &dyn.SharedRef): str {
    return obj.Get[T]().Name()
}

ReadStoreDynShared.AdaptID[T: ReadStore](obj: &dyn.SharedRef): u64 {
    return obj.Get[T]().ID()
}

impl ReadStore for ReadStoreDynShared {
    Get(&self, key: str): Missing!int {
        f := self.table.get
        return try f(&self.obj, key)
    }
    Name(&self): str {
        f := self.table.name
        return f(&self.obj)
    }
    ID(&self): u64 {
        f := self.table.id
        return f(&self.obj)
    }
}
`

// TestSTDDYN_SharedGolden: gen dyn.OfShared emits plain view struct IDynShared
// with dyn.SharedRef, T: I + Share constructor, &dyn.SharedRef adapters, and
// checks cleanly.
func TestSTDDYN_SharedGolden(t *testing.T) {
	t.Parallel()
	out, status, view := dynView(t, sharedStoreIface+"\nexport Main(sys: &System) {\n}\n")
	if status != 0 {
		t.Fatalf("mk check: exit %d\n%s", status, out)
	}
	if view != sharedStoreGolden {
		t.Errorf("gen view:\n%s\nwant:\n%s", view, sharedStoreGolden)
	}
}

// TestSTDDYN_SharedRefusals: dyn.OfShared refuses mut self methods and all
// common invalid interfaces with E0903 at I, never E0905.
func TestSTDDYN_SharedRefusals(t *testing.T) {
	t.Parallel()
	for _, c := range []struct{ name, decl, msg string }{
		{"struct", "struct I {\n    x: int\n}", "dyn.OfShared: needs an interface"},
		{"empty", "interface I {\n}", "the interface has no method"},
		{"mut-self", "interface I {\n    Get(&self): int\n    Reset(mut self)\n}", "takes mut self"},
		{"value", "interface I {\n    Close(self)\n}", "takes self by value"},
		{"static", "interface I {\n    Count(): int\n}", "has no receiver"},
		{"generic", "interface I {\n    Map[U](&self, u: U): int\n}", "has type parameters"},
		{"flow", "interface I {\n    Name(&self): str from self\n}", "declares a flow clause"},
		{"const", "interface I {\n    At(&self, const n: int): int\n}", "has a const parameter"},
		{"self-param", "interface I {\n    Same(&self, other: &Self): bool\n}", "mentions Self"},
		{"of", "interface I {\n    Of(&self): int\n}", "is Of, Obj or Table or starts with Adapt"},
		{"obj", "interface I {\n    Obj(&self): int\n}", "is Of, Obj or Table or starts with Adapt"},
		{"table", "interface I {\n    Table(&self)\n}", "is Of, Obj or Table or starts with Adapt"},
		{"adapt", "interface I {\n    AdaptRead(&self): int\n}", "is Of, Obj or Table or starts with Adapt"},
	} {
		t.Run(c.name, func(t *testing.T) {
			t.Parallel()
			out, _ := dynCheck(t, "import std.dyn\n\n"+c.decl+"\n\ngen dyn.OfShared(I)\n")
			if got := strings.Join(diagCodes(out), ","); got != "3 E0903" {
				t.Errorf("want one E0903 at the interface (line 3), got %q\n%s", got, out)
			}
			if !strings.Contains(out, c.msg) || !strings.Contains(out, "generator: dyn.OfShared") {
				t.Errorf("want %q from generator dyn.OfShared\n%s", c.msg, out)
			}
			if strings.Contains(out, "E0905") {
				t.Errorf("dyn.OfShared emitted invalid code:\n%s", out)
			}
		})
	}
}

// TestSTDDYN_SharedRefLoansAndShare: SharedRef and IDynShared are plain view
// (copyable, concurrent shared reads, mutating while live is E0504, escape is
// E0603), private fields are sealed (E0204), and non-Share T is rejected (E0701).
func TestSTDDYN_SharedRefLoansAndShare(t *testing.T) {
	t.Parallel()
	base := `import std.dyn

interface Reader {
    Read(&self): int
}

gen dyn.OfShared(Reader)

struct Val {
    n: int
}

impl Reader for Val {
    Read(&self): int {
        return self.n
    }
}

struct NonShareBox {
    c: Cell[int]
}

impl Reader for NonShareBox {
    Read(&self): int {
        return self.c.Load()
    }
}
`
	for _, c := range []struct{ name, body, want string }{
		{"read-p", "Peek(r: &dyn.SharedRef): &u8 {\n    return r.p\n}\n", "E0204"},
		{"literal", "Forge(p: &u8): dyn.SharedRef {\n    return dyn.SharedRef(p: p, key: 0)\n}\n", "E0204"},
		{"escape-ref", "Leak(): dyn.SharedRef {\n    x := 1\n    return dyn.SharedRef.Of(&x)\n}\n", "E0603"},
		{"escape-dyn", "LeakDyn(): ReaderDynShared {\n    v := Val(n: 1)\n    return ReaderDynShared.Of(&v)\n}\n", "E0603"},
		{"mut-while-live", "Mutate(): int {\n    var v := Val(n: 1)\n    d := ReaderDynShared.Of(&v)\n    v.n += 1\n    return d.Read()\n}\n", "E0502"},
		{"non-share-ref", "BadRef(b: &NonShareBox): dyn.SharedRef {\n    return dyn.SharedRef.Of(b)\n}\n", "E0701"},
		{"non-share-dyn", "BadDyn(b: &NonShareBox): ReaderDynShared {\n    return ReaderDynShared.Of(b)\n}\n", "E0701"},
		{"copy-and-read", "Both(): int {\n    v := Val(n: 7)\n    d1 := ReaderDynShared.Of(&v)\n    d2 := d1\n    return d1.Read() + d2.Read() + v.n\n}\n", ""},
		{"share-generic", "NeedShare[T: Share](x: T): T {\n    return x\n}\n\nPass(v: &Val): int {\n    d := ReaderDynShared.Of(v)\n    d2 := NeedShare(d)\n    return d2.Read()\n}\n", ""},
	} {
		t.Run(c.name, func(t *testing.T) {
			t.Parallel()
			out, status := dynCheck(t, base+c.body)
			codes := diagCodes(out)
			if c.want == "" {
				if status != 0 || len(codes) != 0 {
					t.Errorf("want no diagnostic, exit %d\n%s", status, out)
				}
				return
			}
			found := false
			for _, code := range codes {
				found = found || strings.HasSuffix(code, " "+c.want)
			}
			if !found {
				t.Errorf("want %s, got %v\n%s", c.want, codes, out)
			}
		})
	}
}
