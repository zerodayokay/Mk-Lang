// Why: the rounds deref-field, index-cast and unused-param drop text that is
// everywhere, so a case they get wrong would be wrong in many places.
// What: each round on the shapes it rewrites and the ones it leaves, the
// middle form of the changed bodies before and after, and normalBody's own
// refusal to call different bodies the same.
// How: runs mk fix --canonical on a package in a temporary directory and
// compares CheckedBodies of the two texts.

package driver

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// deadPkg writes a package of one file that may hold unsafe blocks.
func deadPkg(t *testing.T, src, mk string) string {
	t.Helper()
	dir := t.TempDir()
	for name, text := range map[string]string{
		"pkg.mk": "// kept\nconst Package = pkg.Package(\n    name: \"p\",\n    mk: \"" + mk + "\", // the oldest\n    unsafe_modules: [\".\"],\n)\n",
		"lib.mk": src,
	} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(text), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	return dir
}

func bodiesOfDir(t *testing.T, dir string) map[string]BodyText {
	t.Helper()
	m, report, err := CheckedBodies(Config{Root: dir})
	if err != nil || report != "" || len(m) == 0 {
		t.Fatalf("bodies: %v %s", err, report)
	}
	return m
}

// deadFix runs mk fix --canonical on src, checks that a second run changes
// nothing and that every body still does the same, and returns the text.
func deadFix(t *testing.T, src string) string {
	t.Helper()
	dir := deadPkg(t, src, "0.16")
	was := bodiesOfDir(t, dir)
	for i := range 2 {
		s, err := NewSession(Config{Root: dir})
		if err != nil {
			t.Fatal(err)
		}
		res, err := s.Fix(FixOptions{Canonical: true})
		if err != nil || res.Stopped != "clean" {
			t.Fatalf("mk fix --canonical: %v %+v", err, res)
		}
		if i == 1 && len(res.Rounds) != 0 {
			t.Errorf("second run: %+v", res.Rounds)
		}
	}
	now := bodiesOfDir(t, dir)
	for k, w := range was {
		if now[k].Normal != w.Normal {
			t.Errorf("%s changed:\n%s\n%s", k, w.Normal, now[k].Normal)
		}
	}
	got, err := os.ReadFile(filepath.Join(dir, "lib.mk"))
	if err != nil {
		t.Fatal(err)
	}
	return string(got)
}

const deadTypes = `export plain view struct S {
    a: int
    b: []u8
}

S.Get(&self): int {
    return self.a
}

S.Set(mut self, v: int) {
    self.a = v
}

`

func TestCanonicalDerefField(t *testing.T) {
	t.Parallel()
	got := deadFix(t, deadTypes+`export plain view struct Outer {
    s: &S
}

export Read(p: &S, o: Outer): int {
    return (*p).a + (*p).b.Len() + (*p).Get() + (*o.s).a
}

export Write(p: mut S) {
    (*p).a = 3
    (*p).a += 1
    (*p).Set((*p).a)
    q := mut (*p).a
    *q = 5
}

export Twice(p: & &S): int {
    return (*(*p)).a
}

export Raw(p: *S): int {
    unsafe "the caller gives a live pointer" {
        (*p).Set(3)
        return (*p).a
    }
}

export Kept(p: &S): int {
    return (*p). // why
        a
}
`)
	_ = got
	wantLines(t, got,
		"    return p.a + p.b.Len() + p.Get() + o.s.a\n",
		"    p.a = 3\n    p.a += 1\n    p.Set(p.a)\n    q := mut p.a\n",
		"    return p.a\n",
		"        (*p).Set(3)\n        return (*p).a\n")
}

func TestCanonicalIndexCast(t *testing.T) {
	t.Parallel()
	got := deadFix(t, `export struct Own {
    n: int
}

Own.At(&self, i: int): int {
    return self.n + i
}

Bump(i: mut u32): int {
    *i += 1
    return 1
}

export Read(xs: []u8, a: [4]int, s: str, i: u32, j: i32, k: u8): int {
    n := xs[int(i)] + xs[int(j)] + xs[int(i + 1)] + xs[int(k >> 2)..int(i)][0]
    t := s[int(k)..int(k) + 1]
    return a[int(k & 3)] + int(n) + t.Len()
}

export Write(xs: mut []u8, i: u16) {
    xs[int(i)] = 3
    xs[int(i)] += xs[int(i) + 1]
}

export Late(xs: [][]u8, i: u32): u8 {
    var at := i
    return xs[int(at)][Bump(mut at)] + xs[int(at)][0]
}

export Kept(o: &Own, xs: []u8, i: u64, k: u32): int {
    return o.At(int(k)) + int(xs[Cast[int](i)]) + int(k)
}
`)
	wantLines(t, got,
		"    n := xs[i] + xs[j] + xs[i + 1] + xs[k >> 2..i][0]\n",
		"    t := s[k..int(k) + 1]\n",
		"a[k & 3]",
		"    xs[i] = 3\n    xs[i] += xs[int(i) + 1]\n",
		"    return o.At(int(k)) + int(xs[Cast[int](i)]) + int(k)\n")
}

func TestCanonicalUnusedParam(t *testing.T) {
	t.Parallel()
	got := deadFix(t, deadTypes+`export Drops(p: &S, q: S, r: mut S, n: int): int {
    _ = p
    _ = q
    _ = r
    return n
}

export Empty(n: int) {
    _ = n
}

S.Self(&self, n: int): int {
    _ = self
    return n
}

export Lit(xs: []int): int {
    f := fn(a: int, b: int): int {
        _ = b
        return a
    }
    return f(xs.Len(), 1)
}

export Beside(n: int) {
    _ = n // the driver counts them
}

export Above(n: int, m: int): int {
    // Both are for other targets.
    _ = n
    _ = m
    return 1
}

export Local(n: int) {
    x := n + 1
    _ = x
}
`)
	wantLines(t, got,
		"n: int): int {\n    return n\n}\n",
		"        return a\n    }\n",
		"    _ = n // the driver counts them\n",
		"    // Both are for other targets.\n    _ = n\n    _ = m\n    return 1\n",
		"    x := n + 1\n    _ = x\n")
	for _, gone := range []string{"_ = p\n", "_ = q\n", "_ = self\n", "_ = b\n", "Empty(n: int) {\n    _ = n\n"} {
		if strings.Contains(got, gone) {
			t.Errorf("%q is still there:\n%s", gone, got)
		}
	}
}

// TestNormalBodyKeepsDifferences: the normal form leaves out temporaries, not
// a value read at another time, a check, an operand or a call.
func TestNormalBodyKeepsDifferences(t *testing.T) {
	t.Parallel()
	pair := func(a, b string) map[string]BodyText {
		return bodiesOfDir(t, deadPkg(t, deadTypes+`Bump(i: mut int): int {
    *i += 1
    return *i
}

export A(xs: []int, m: mut []int, i: i32, j: u32, p: mut S): int {
    var n := 1
`+a+`
}

export B(xs: []int, m: mut []int, i: i32, j: u32, p: mut S): int {
    var n := 1
`+b+`
}
`, "0.16"))
	}
	for _, tc := range []struct {
		name, a, b string
		same       bool
	}{
		{"index", "    return xs[int(i)] + n", "    return xs[i] + n", true},
		{"other index", "    return xs[int(i)] + n", "    return xs[j] + n", false},
		{"order of a write", "    k := n\n    n = 2\n    return k + n", "    n = 2\n    k := n\n    return k + n", false},
		{"load before a store", "    m[0] = xs[1] + m[1]\n    return n", "    m[1] = xs[1] + m[0]\n    return n", false},
		{"call order", "    return n + Bump(mut n)", "    return Bump(mut n) + n", false},
		{"method through a reference", "    (*p).Set(n)\n    return n", "    p.Set(n)\n    return n", true},
		{"constant", "    p.Set(1)\n    return n", "    p.Set(2)\n    return n", false},
		{"a dropped call", "    p.Set(n)\n    return n", "    return n", false},
	} {
		m := pair(tc.a, tc.b)
		var got [2]string
		for k, v := range m {
			for i, name := range []string{"A", "B"} {
				if strings.HasSuffix(k, "."+name) {
					got[i] = strings.Replace(v.Normal, "body "+k, "body", 1)
				}
			}
		}
		if (got[0] == got[1]) != tc.same {
			t.Errorf("%s: same = %t, want %t\n%s\n%s", tc.name, !tc.same, tc.same, got[0], got[1])
		}
	}
}
