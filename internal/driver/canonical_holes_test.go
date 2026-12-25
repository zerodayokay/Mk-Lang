// Why: a field of a record is read where it stands and a hole's name before
// all of them, so taking one out can print another value without an error.
// What: the fields hole-name takes out, and the near misses that stay.
// How: mk fix --canonical on one package (deadFix); steady and holePaths are
// asked without the comparison of middle forms, which would hide them.

package driver

import (
	"strings"
	"testing"
)

const holeDecls = `struct Row {
    export name: str
    export line: int
}

struct Out {
    export row: Row
    path: str
}

const Limit = 40

Bump(n: mut int): int {
    *n += 1
    return *n
}

Twice(n: int): int { return n * 2 }

Text(n: int): str { return if n > 1 { "s" } else { "" } }

struct Bag {
    xs: mut int
}

impl Format for Bag {
    Format(&self, w: mut Writer): WriteError!void { try w.Str("bag") }
}

Bag.Count(mut self): int { return 1 }

// Prints the names of the record too.
Keys[A: Fields[Format] + Fields[Eq] + Plain](w: mut Writer, const f: str, args: A): WriteError!void {
    for field, _ in fields(&args) {
        try w.Str(field)
    }
    try Print(w, f, args)
}

// Prints the size of the record too.
Size[A: Fields[Format] + Plain](w: mut Writer, const f: str, args: A): WriteError!void {
    n := SizeOf[A]()
    try Print(w, f, args)
    try Print(w, "{n}\n")
}

// Tells one record from all others.
IsLine[A: Fields[Format] + Plain](w: mut Writer, const f: str, args: A): WriteError!void {
    if A is (line: int) { try w.Str("line!") }
    try Print(w, f, args)
}

// Prints the text itself.
Raw[A: Fields[Format] + Plain](w: mut Writer, const f: str, args: A): WriteError!void {
    try w.Str(f)
    try Print(w, f, args)
}

// Hands the record to one that looks at it.
Via[A: Fields[Format] + Plain](w: mut Writer, const f: str, args: A): WriteError!void {
    try Size(w, f, args)
}

// Only formats, through another that does.
Say[A: Fields[Format] + Plain](w: mut Writer, const f: str, args: A): WriteError!void {
    try w.Str("say ")
    try Print(w, f, args)
}

struct Log {
    n: int
}

Log.Line[A: Fields[Format] + Plain](mut self, w: mut Writer, const f: str, args: A): WriteError!void {
    try Say(w, f, args)
}
`

var holeCases = []struct{ name, sig, body, want string }{
	{"Bare", "(w: mut Writer, n: int): WriteError!void", `try Print(w, "{n}\n", (n))`, `try Print(w, "{n}\n")`},
	{"Named", "(w: mut Writer, n: int): WriteError!void", `try Print(w, "{n:03}\n", (n: n))`, `try Print(w, "{n:03}\n")`},
	{"Path", "(w: mut Writer, r: &Row): WriteError!void", `try Print(w, "{line:03} {line} {name}\n", (line: r.line, name: r.name))`, `try Print(w, "{r.line:03} {r.line} {r.name}\n")`},
	{"Under", "(w: mut Writer, o: &Out): WriteError!void", `try Print(w, "{r.name}\n", (r: o.row))`, `try Print(w, "{o.row.name}\n")`},
	{"Whole", "(w: mut Writer, r: Row): WriteError!void", `try Print(w, "{r.name}:{r.line}\n", (r))`, `try Print(w, "{r.name}:{r.line}\n")`},
	{"Referred", "(w: mut Writer, r: &Row): WriteError!void", `try Print(w, "{r.name}:{r.line} {k}\n", (r, k: 1))`, `try Print(w, "{r.name}:{r.line} {k}\n", (k: 1))`},
	{"Computed", "(w: mut Writer, s: u64, k: int): WriteError!void", "code := k + 1\n    " + `try Print(w, "{seed} {l} {c}\n", (seed: s, l: k % 2 == 0, c: code))`, "code := k + 1\n    " + `try Print(w, "{s} {l} {code}\n", (l: k % 2 == 0))`},
	{"Global", "(w: mut Writer): WriteError!void", `try Print(w, "{max}\n", (max: Limit))`, `try Print(w, "{Limit}\n")`},
	{"Lent", "(w: mut Writer, b: Bag): WriteError!void", `try Print(w, "{b}\n", (b: &b))`, `try Print(w, "{b}\n")`},
	{"First", "(w: mut Writer, n: int, m: int): WriteError!void", `try Print(w, "{n} {t} {m}\n", (n, t: Twice(n), m))`, `try Print(w, "{n} {t} {m}\n", (t: Twice(n), m))`},
	{"AfterSteady", "(w: mut Writer, n: int, r: &Row): WriteError!void", `try Print(w, "{s} {n}\n", (s: r.line + 1, n))`, `try Print(w, "{s} {n}\n", (s: r.line + 1))`},
	{"Swap", "(w: mut Writer, a: int, b: int): WriteError!void", `try Print(w, "{a} {b}\n", (a: b, b: a))`, `try Print(w, "{b} {a}\n")`},
	{"Half", "(w: mut Writer, r: &Row): WriteError!void", `try Print(w, "{l} {t}\n", (l: r.line, t: Text(1)))`, `try Print(w, "{r.line} {t}\n", (t: Text(1)))`},
	{"Broken", "(w: mut Writer, n: int): WriteError!void", "try Print(\n        w,\n        \"{n}\\n\",\n        (n),\n    )", `try Print(w, "{n}\n")`},
	{"BrokenHalf", "(w: mut Writer, n: int): WriteError!void", "try Print(\n        w,\n        \"{n} {t}\\n\",\n        (\n            n,\n            t: Twice(n),\n        ),\n    )", `try Print(w, "{n} {t}\n", (t: Twice(n)))`},
	{"NoRecord", "(w: mut Writer, n: int): WriteError!void", `try Print(w, "{n}\n", ())`, `try Print(w, "{n}\n")`},
	{"NoRecordForward", "(sys: &System, n: int): WriteError!void", `try sys.Print("{n:>5}\n", ())`, `try sys.Print("{n:>5}\n")`},
	{"Padded", "(w: mut Writer, r: &Row): WriteError!void", `try Print(w, "{n:>5}|{l:<4}\n", (n: r.name, l: r.line))`, `try Print(w, "{r.name:>5}|{r.line:<4}\n")`},
	{"Forwarded", "(sys: &System, r: &Row): WriteError!void", `try sys.Print("{line:>5}|{who}\n", (line: r.line, who: r.name))`, `try sys.Print("{r.line:>5}|{r.name}\n")`},
	{"Same", "(w: mut Writer, n: int): WriteError!void", `try Keys(w, "{n}\n", (n: n))`, `try Keys(w, "{n}\n")`},
	{"Handed", "(w: mut Writer, r: &Row): WriteError!void", `try Say(w, "{line}\n", (line: r.line))`, `try Say(w, "{r.line}\n")`},
	{"HandedTwice", "(l: mut Log, w: mut Writer, r: &Row): WriteError!void", `try l.Line(w, "{line} {n}\n", (line: r.line, n: r.line))`, `try l.Line(w, "{r.line} {r.line}\n")`},
	{"SameTwo", "(w: mut Writer, n: int, m: int): WriteError!void", `try Size(w, "{n} {m}\n", (n, m))`, `try Size(w, "{n} {m}\n")`},
	// Near misses.
	{"Sized", "(w: mut Writer, r: &Row): WriteError!void", `try Size(w, "{line} {b}\n", (line: r.line, b: r.line))`, ""},
	{"SizedOther", "(w: mut Writer, n: int, m: int): WriteError!void", `try Size(w, "{m} {n}\n", (n, m))`, ""},
	{"SizedHalf", "(w: mut Writer, n: int): WriteError!void", `try Size(w, "{n} {t}\n", (n, t: Twice(n)))`, ""},
	{"Told", "(w: mut Writer, r: &Row): WriteError!void", `try IsLine(w, "{line}\n", (line: r.line))`, ""},
	{"RawText", "(w: mut Writer, r: &Row): WriteError!void", `try Raw(w, "{line}\n", (line: r.line))`, ""},
	{"Through", "(w: mut Writer, r: &Row): WriteError!void", `try Via(w, "{line}\n", (line: r.line))`, ""},
	// The loan would be formed after the copies: the same, but not provably.
	{"LentAndCalled", "(w: mut Writer, r: &Row, b: Bag): WriteError!void", `try Print(w, "{b} {l} {t}\n", (b: &b, l: r.line, t: Text(1)))`, ""},
	{"KeyNames", "(w: mut Writer, r: &Row): WriteError!void", `try Keys(w, "{line}\n", (line: r.line))`, ""},
	{"Bumped", "(w: mut Writer, start: int): WriteError!void", "var n := start\n    " + `try Print(w, "{m} {n}\n", (m: Bump(mut n), n))`, ""},
	{"BumpedPath", "(w: mut Writer, start: Row): WriteError!void", "var r := start\n    " + `try Print(w, "{m} {n}\n", (m: Bump(mut r.line), n: r.line))`, ""},
	{"BumpedDeep", "(w: mut Writer, start: int): WriteError!void", "var n := start\n    " + `try Print(w, "{m} {n}\n", (m: 1 + (if n > 0 { Bump(mut n) } else { 0 }), n))`, ""},
	{"Taken", "(w: mut Writer, r: Row): WriteError!void", `try Print(w, "{r} {n}\n", (r: Twice(1), n: r.line))`, ""},
	{"Literal", "(w: mut Writer): WriteError!void", `try Print(w, "{y}\n", (y: true))`, ""},
	{"Expr", "(w: mut Writer, n: int): WriteError!void", `try Print(w, "{n}\n", (n: n + 1))`, ""},
	{"Read", "(w: mut Writer, r: &int): WriteError!void", `try Print(w, "{x}\n", (x: *r))`, ""},
	{"Written", "(w: mut Writer, b: mut Bag): WriteError!void", `try Print(w, "{n} {k}\n", (n: b.Count(), k: Text(1)))`, ""},
	{"Comment", "(w: mut Writer, n: int): WriteError!void", "try Print(\n        w,\n        \"{n}\\n\",\n        (n), // how many\n    )", "try Print(\n        w,\n        \"{n}\\n\", // how many\n    )"},
	{"CommentInside", "(w: mut Writer, n: int): WriteError!void", "try Print(\n        w,\n        \"{n}\\n\",\n        (\n            // how many\n            n,\n        ),\n    )", ""},
}

func TestCanonicalHoleNames(t *testing.T) {
	t.Parallel()
	got := deadFix(t, holeSrc())
	for _, c := range holeCases {
		want := c.want
		if want == "" {
			want = c.body
		}
		_, after, _ := strings.Cut(got, "\n"+c.name+c.sig+" {\n")
		body, _, _ := strings.Cut(after, "\n}\n")
		if body != "    "+want {
			t.Errorf("%s:\n%s\nwant\n    %s", c.name, body, want)
		}
	}
}

func holeSrc() string {
	var src strings.Builder
	src.WriteString(holeDecls)
	for _, c := range holeCases {
		src.WriteString("\n" + c.name + c.sig + " {\n    " + c.body + "\n}\n")
	}
	return src.String()
}

// TestStdOnlyFormats: std's functions of Print's shape only format their record,
// which onlyFormats takes for granted.
func TestStdOnlyFormats(t *testing.T) {
	t.Parallel()
	s, err := NewSession(Config{StdTests: "std", CacheDir: t.TempDir()})
	if err != nil {
		t.Fatal(err)
	}
	if res := s.Check(); len(res.Report.Diags) > 0 {
		t.Fatal(diagLines(res))
	}
	n := 0
	for _, m := range s.subjectMods() {
		if m.cmod == nil {
			continue
		}
		for _, id := range s.unitsOf(m) {
			if !s.printShaped(id, s.w.sem5.known.Format) {
				continue
			}
			n++
			if key := s.w.items.Get(id).Key.String(); key != "std.core.Print" && !s.handsOn(m, id) {
				t.Errorf("%s does more with its record than format it", key)
			}
		}
	}
	if n < 12 {
		t.Errorf("%d functions of Print's shape found", n)
	}
}
