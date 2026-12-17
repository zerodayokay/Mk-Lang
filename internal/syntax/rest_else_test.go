// Why: partial destructuring (`..`), zero-fill construction (`..zero`),
// mutable and destructuring optional-binding conditions, and bare `else`
// control-transfer branches extend the core statement and expression covers;
// each form and its delimiter interactions need pinned parse tests.
//
// What: TestPatternRest, TestRestZero, TestBindCondForms, TestForCondVsIn,
// and TestElseJump.
//
// How: parses sources through parse (which runs ast.Validate and checks the
// depth limit), verifies tree shapes and exact AST flags/spans, and checks
// diagnostic codes and messages on rejected forms.

package syntax

import (
	"testing"

	"mk/internal/ast"
)

func TestPatternRest(t *testing.T) {
	t.Parallel()
	runCases(t, []pcase{
		{name: "struct all rest", src: "F(p: Foo) {\n    Foo(..) := p\n}\n",
			tree: []string{"DestructureStmt reinterpreted\n        RecordPat rest\n          Path\n            Ident Foo"}},
		{name: "qualified struct all rest", src: "F(p: m.Foo) {\n    m.Foo(..) := p\n}\n",
			tree: []string{"RecordPat rest\n          Path\n            Ident m\n            Ident Foo"}},
		{name: "struct rest trailing comma", src: "F(p: Foo) {\n    Foo(..,) := p\n}\n",
			tree: []string{"RecordPat rest\n          Path\n            Ident Foo"}},
		{name: "nested struct rest", src: "F(o: Outer) {\n    Outer(a: Inner(x, ..), ..) := o\n}\n",
			tree: []string{"RecordPat rest", "PathPattern fields rest\n                Path\n                  Ident Inner\n                PatField\n                  Ident x"}},
		{name: "nested struct all rest", src: "F(o: Outer) {\n    Outer(inner: Inner(..), b) := o\n}\n",
			tree: []string{"PathPattern fields rest\n                Path\n                  Ident Inner"}},
		{name: "nested qualified rest", src: "F(o: Outer) {\n    Outer(inner: m.Inner(a, ..), b) := o\n}\n",
			tree: []string{"PathPattern fields rest\n                Path\n                  Ident m\n                  Ident Inner"}},
		{name: "nested variant rest in destructure", src: "F(o: Outer) {\n    Outer(inner: .Rect(w, ..), ..) := o\n}\n",
			tree: []string{"VariantPattern fields rest\n                Ident Rect\n                PatField\n                  Ident w"}},
		{name: "nested variant all rest in destructure", src: "F(o: Outer) {\n    Outer(inner: .Rect(..), ..) := o\n}\n",
			tree: []string{"VariantPattern fields rest\n                Ident Rect"}},
		{name: "nested some struct rest", src: "F(o: Outer) {\n    Outer(a: some(Inner(x, ..)), ..) := o\n}\n",
			tree: []string{"SomePattern\n                PathPattern fields rest"}},
		{name: "record nested struct rest", src: "F(o: Outer) {\n    (inner: Inner(a, ..), ..) := o\n}\n",
			tree: []string{"RecordPat rest", "PathPattern fields rest"}},
		{name: "match variant and path rest", src: "F(x: E) {\n    match x {\n        .A(a, ..) { }\n        .B(..) { }\n        .C(w, ..,) { }\n        Shape.Rect(w, ..) { }\n        Point(x, ..) { }\n        Point(..) { }\n        S(..) { }\n    }\n}\n",
			tree: []string{
				"VariantPattern fields rest\n            Ident A\n            PatField\n              Ident a",
				"VariantPattern fields rest\n            Ident B",
				"VariantPattern fields rest\n            Ident C",
				"PathPattern fields rest\n            Path\n              Ident Shape\n              Ident Rect",
				"PathPattern fields rest\n            Path\n              Ident Point\n            PatField\n              Ident x",
				"PathPattern fields rest\n            Path\n              Ident S",
			}},
		{name: "match nested rest", src: "F(o: Outer) {\n    match o {\n        Outer(inner: Inner(x, ..), ..) { }\n    }\n}\n",
			tree: []string{"PathPattern fields rest\n            Path\n              Ident Outer", "PathPattern fields rest\n                Path\n                  Ident Inner"}},
		{name: "match alt rest", src: "F(x: E) {\n    match x {\n        .A(x, ..) | .B(x, ..) { }\n    }\n}\n",
			tree: []string{"AltPattern\n            VariantPattern fields rest", "VariantPattern fields rest\n              Ident B"}},
		{name: "match field named zero before rest", src: "F(x: P) {\n    match x {\n        Point(zero, ..) { }\n    }\n}\n",
			tree: []string{"PathPattern fields rest\n            Path\n              Ident Point\n            PatField\n              Ident zero"}},
		{name: "unnamed empty rest rejected", src: "F(p: P) {\n    (..) := p\n}\n", codes: "E0101", msg: "nothing to bind"},
		{name: "unnamed empty rejected", src: "F(p: P) {\n    () := p\n}\n", codes: "E0101", msg: "nothing to bind"},
		{name: "bare struct rest without bind", src: "F() {\n    Foo(..)\n}\n", codes: "E0101"},
		{name: "nested rest without bind", src: "F() {\n    Outer(inner: Inner(a, ..))\n}\n", codes: "E0101"},
		{name: "expr struct rest rejected", src: "F() {\n    x := Foo(..)\n}\n", codes: "E0101"},
		{name: "match rest not last variant", src: "F(x: E) {\n    match x {\n        .Rect(.., w) { }\n    }\n}\n", codes: "E0101", msg: "`..` must be last"},
		{name: "match rest not last middle", src: "F(x: E) {\n    match x {\n        .Rect(w, .., h) { }\n    }\n}\n", codes: "E0101", msg: "`..` must be last"},
		{name: "match rest not last path", src: "F(x: P) {\n    match x {\n        Point(.., x) { }\n    }\n}\n", codes: "E0101", msg: "`..` must be last"},
		{name: "match rest before zero field", src: "F(x: P) {\n    match x {\n        Point(.., zero) { }\n    }\n}\n", codes: "E0101", msg: "`..` must be last"},
		{name: "destructure rest not last", src: "F(p: P) {\n    Point(.., x) := p\n}\n", codes: "E0101", msg: "`..` must be last"},
		{name: "record rest not last", src: "F(p: P) {\n    (a, .., b) := p\n}\n", codes: "E0101", msg: "`..` must be last"},
		{name: "match rest zero rejected", src: "F(x: P) {\n    match x {\n        Point(x, ..zero) { }\n    }\n}\n", codes: "E0101", msg: "use `..` in patterns, `..zero` in construction"},
		{name: "match variant rest zero rejected", src: "F(x: E) {\n    match x {\n        .Rect(..zero) { }\n    }\n}\n", codes: "E0101", msg: "use `..` in patterns, `..zero` in construction"},
	})
}

func TestRestZero(t *testing.T) {
	t.Parallel()
	runCases(t, []pcase{
		{name: "all zero", src: "F() {\n    x := Foo(..zero)\n}\n",
			tree: []string{"CallExpr zero\n          Ident Foo"}},
		{name: "all zero trailing comma", src: "F() {\n    x := Foo(..zero,)\n}\n",
			tree: []string{"CallExpr zero\n          Ident Foo"}},
		{name: "named and zero", src: "F() {\n    x := Foo(a: 1, ..zero)\n}\n",
			tree: []string{"CallExpr zero\n          Ident Foo\n          Arg\n            Ident a"}},
		{name: "named and zero trailing comma", src: "F() {\n    x := Foo(a: 1, ..zero,)\n}\n",
			tree: []string{"CallExpr zero"}},
		{name: "positional and zero", src: "F(x: int) {\n    y := Foo(x, ..zero)\n}\n",
			tree: []string{"CallExpr zero\n          Ident Foo\n          Arg\n            Ident x"}},
		{name: "qualified and generic zero", src: "F() {\n    a := m.Foo(x: 1, ..zero)\n    b := Box[int](v: 2, ..zero)\n}\n",
			tree: []string{"CallExpr zero\n          FieldExpr", "CallExpr zero\n          IndexExpr"}},
		{name: "statement cover mode zero", src: "F() {\n    Foo(..zero)\n    Foo(a: 1, ..zero)\n}\n",
			tree: []string{"ExprStmt\n        CallExpr zero\n          Ident Foo"}},
		{name: "nested zero", src: "F() {\n    x := Foo(inner: Bar(..zero), ..zero)\n}\n",
			tree: []string{"CallExpr zero\n          Ident Foo", "CallExpr zero\n              Ident Bar"}},
		{name: "postfix after zero", src: "F() {\n    x := Foo(..zero).a\n}\n",
			tree: []string{"FieldExpr\n          CallExpr zero"}},
		{name: "zero stays ordinary ident", src: "struct Holder {\n    zero: int\n}\nF() {\n    zero := 0\n    var z := Point(zero)\n    a := Point(zero: 1)\n    b := Point(zero: zero, ..zero)\n    f(zero)\n}\n",
			tree: []string{"BindStmt\n        Ident zero", "CallExpr\n          Ident Point\n          Arg\n            Ident zero", "CallExpr zero"}},
		{name: "Zero uppercase is universe name", src: "F() {\n    Zero := 0\n}\n", codes: "E0102", msg: "`Zero` is a universe name"},
		{name: "arg after zero", src: "F() {\n    x := Foo(..zero, b: 1)\n}\n", codes: "E0101", msg: "..zero must be the last argument"},
		{name: "arg after named zero", src: "F() {\n    x := Foo(a: 1, ..zero, b: 2)\n}\n", codes: "E0101", msg: "..zero must be the last argument"},
		{name: "duplicate zero", src: "F() {\n    x := Foo(..zero, ..zero)\n}\n", codes: "E0101", msg: "..zero must be the last argument"},
		{name: "zero in struct destructure", src: "F(x: Foo) {\n    Foo(a, ..zero) := x\n}\n", codes: "E0101", msg: "use `..` in patterns, `..zero` in construction"},
		{name: "all zero in struct destructure", src: "F(x: Foo) {\n    Foo(..zero) := x\n}\n", codes: "E0101", msg: "use `..` in patterns, `..zero` in construction"},
		{name: "zero in nested destructure", src: "F(x: Outer) {\n    Outer(inner: Inner(a, ..zero)) := x\n}\n", codes: "E0101", msg: "use `..` in patterns, `..zero` in construction"},
		{name: "zero in record destructure", src: "F(x: R) {\n    (a, ..zero) := x\n}\n", codes: "E0101", msg: "use `..` in patterns, `..zero` in construction"},
	})

	// Check exact RestZeroSpan bytes.
	r := parse(t, "F() {\n    x := Foo(a: 1, ..zero)\n}\n", Options{})
	if len(r.diags) != 0 {
		t.Fatalf("unexpected diagnostics: %v", r.codes())
	}
	var call *ast.CallExpr
	ast.Inspect(r.file, func(n ast.Node) bool {
		if c, ok := n.(*ast.CallExpr); ok {
			call = c
		}
		return true
	})
	if call == nil || !call.RestZero {
		t.Fatalf("expected CallExpr with RestZero=true, got %#v", call)
	}
	if got := r.src.Slice(call.RestZeroSpan); got != "..zero" {
		t.Errorf("RestZeroSpan slice = %q, want %q", got, "..zero")
	}
}

func TestBindCondForms(t *testing.T) {
	t.Parallel()
	runCases(t, []pcase{
		{name: "if var name", src: "F(opt: ?int) {\n    if var x := opt { }\n}\n",
			tree: []string{"IfStmt\n        BindCond var\n          Ident x\n          Ident opt"}},
		{name: "if record pat", src: "F(opt: ?R) {\n    if (a, b) := opt { }\n}\n",
			tree: []string{"IfStmt\n        BindCond\n          RecordPat\n            PatField\n              Ident a\n            PatField\n              Ident b\n          Ident opt"}},
		{name: "if var record pat", src: "F(opt: ?R) {\n    if var (a, ..) := opt { }\n}\n",
			tree: []string{"BindCond var\n          RecordPat rest"}},
		{name: "if var struct rest", src: "F(opt: ?S) {\n    if var S(a, ..) := opt { }\n}\n",
			tree: []string{"BindCond var\n          RecordPat rest\n            Path\n              Ident S\n            PatField\n              Ident a"}},
		{name: "if struct all rest", src: "F(opt: ?S) {\n    if S(..) := opt { }\n}\n",
			tree: []string{"BindCond\n          RecordPat rest\n            Path\n              Ident S"}},
		{name: "if qualified nested struct", src: "F(opt: ?m.S) {\n    if m.S(a, b: Inner(c, ..), ..) := opt { }\n}\n",
			tree: []string{"BindCond\n          RecordPat rest", "PathPattern fields rest"}},
		{name: "if array pat", src: "F(opt: ?[2]int) {\n    if [a, b] := opt { }\n    if var [c, d] := opt { }\n}\n",
			tree: []string{"BindCond\n          RecordPat elems", "BindCond var\n          RecordPat elems"}},
		{name: "for var name", src: "F(opt: ?int) {\n    for var x := opt { }\n}\n",
			tree: []string{"ForStmt\n        BindCond var\n          Ident x\n          Ident opt"}},
		{name: "for record pat", src: "F(opt: ?R) {\n    for (a, b) := opt { }\n}\n",
			tree: []string{"ForStmt\n        BindCond\n          RecordPat"}},
		{name: "for struct rest", src: "F(opt: ?S) {\n    for S(a, ..) := opt { }\n    for var m.S(a, ..) := opt { }\n}\n",
			tree: []string{"ForStmt\n        BindCond\n          RecordPat rest", "ForStmt\n        BindCond var\n          RecordPat rest"}},
		{name: "for array pat", src: "F(opt: ?[2]int) {\n    for [a, b] := opt { }\n    for var [c, d] := opt { }\n}\n",
			tree: []string{"ForStmt\n        BindCond\n          RecordPat elems", "ForStmt\n        BindCond var\n          RecordPat elems"}},
		{name: "if is cond still works", src: "F[T]() {\n    if T is u8 { }\n}\n",
			tree: []string{"IfStmt\n        IsCond"}},
		{name: "if var without bind", src: "F(x: bool) {\n    if var x { }\n}\n", codes: "E0101", msg: "expected `:=` after `var` in condition"},
		{name: "for var without bind", src: "F(x: bool) {\n    for var x { }\n}\n", codes: "E0101", msg: "expected `:=` after `var` in condition"},
		{name: "if var expr without bind", src: "F(a: int, b: int) {\n    if var a == b { }\n}\n", codes: "E0101", msg: "expected `:=` after `var` in condition"},
		{name: "if stray rest without bind", src: "F() {\n    if S(a, ..) { }\n}\n", codes: "E0101"},
		{name: "if unnamed empty rest", src: "F(opt: ?R) {\n    if (..) := opt { }\n}\n", codes: "E0101", msg: "nothing to bind"},
		{name: "if var keyword name", src: "F(opt: ?int) {\n    if var type := opt { }\n}\n", codes: "E0102", msg: "`type` is a keyword"},
		{name: "if var primitive name", src: "F(opt: ?int) {\n    if var u8 := opt { }\n}\n", codes: "E0102", msg: "`u8` is a predeclared type name"},
		{name: "if pat primitive name", src: "F(opt: ?R) {\n    if (u8, b) := opt { }\n}\n", codes: "E0102", msg: "`u8` is a predeclared type name"},
		{name: "if rest zero rejected", src: "F(opt: ?S) {\n    if S(a, ..zero) := opt { }\n}\n", codes: "E0101", msg: "use `..` in patterns, `..zero` in construction"},
	})
}

func TestForCondVsIn(t *testing.T) {
	t.Parallel()
	// Call conditions and BindConds must never be misclassified as InHead.
	cases := []struct {
		name string
		src  string
		want string
	}{
		{"call cond", "F() {\n    for f(a) { }\n}\n", "ForStmt\n        CallExpr\n          Ident f"},
		{"method call cond", "F() {\n    for m.f(a) { }\n}\n", "ForStmt\n        CallExpr\n          FieldExpr"},
		{"array expr cond", "F() {\n    for [a, b].Len() > 0 { }\n}\n", "ForStmt\n        BinaryExpr >"},
		{"call zero cond", "F() {\n    for Foo(..zero) { }\n}\n", "ForStmt\n        CallExpr zero"},
		{"struct bind cond", "F() {\n    for Foo(a) := opt { }\n}\n", "ForStmt\n        BindCond\n          RecordPat"},
		{"struct in", "F() {\n    for Foo(a, ..) in xs { }\n}\n", "ForStmt\n        InHead\n          RecordPat rest"},
		{"array in", "F() {\n    for [a, b] in xs { }\n}\n", "ForStmt\n        InHead\n          RecordPat elems"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			runCases(t, []pcase{{name: c.name, src: c.src, tree: []string{c.want}}})
		})
	}
}

func TestElseJump(t *testing.T) {
	t.Parallel()
	runCases(t, []pcase{
		{name: "else return bare", src: "F() {\n    x := f() else return\n}\n",
			tree: []string{"ElseExpr\n          CallExpr\n            Ident f\n          Block bare\n            ReturnStmt"}},
		{name: "else return value", src: "F(): int {\n    x := f() else return 0\n    return x\n}\n",
			tree: []string{"ElseExpr\n          CallExpr\n            Ident f\n          Block bare\n            ReturnStmt\n              BasicLit Int 0"}},
		{name: "else name return bare", src: "F() {\n    x := f() else e return\n}\n",
			tree: []string{"ElseExpr\n          CallExpr\n            Ident f\n          Ident e\n          Block bare\n            ReturnStmt"}},
		{name: "else name return value", src: "F(): int {\n    x := f() else e return Wrap(e)\n    return x\n}\n",
			tree: []string{"ElseExpr\n          CallExpr\n            Ident f\n          Ident e\n          Block bare\n            ReturnStmt\n              CallExpr"}},
		{name: "else fail", src: "F(): E!int {\n    x := f() else fail MyErr\n    return x\n}\n",
			tree: []string{"ElseExpr\n          CallExpr\n            Ident f\n          Block bare\n            FailStmt\n              Ident MyErr"}},
		{name: "else name fail", src: "F(): E!int {\n    x := f() else e fail Wrap(e)\n    return x\n}\n",
			tree: []string{"ElseExpr\n          CallExpr\n            Ident f\n          Ident e\n          Block bare\n            FailStmt\n              CallExpr"}},
		{name: "else break and continue", src: "F() {\n    outer: for {\n        a := f() else break\n        b := g() else e break outer\n        c := h() else continue\n        d := k() else e continue outer\n    }\n}\n",
			tree: []string{
				"Block bare\n              BreakStmt",
				"Ident e\n            Block bare\n              BreakStmt\n                Ident outer",
				"Block bare\n              ContinueStmt",
				"Ident e\n            Block bare\n              ContinueStmt\n                Ident outer",
			}},
		{name: "if head else return", src: "F() {\n    if f() else return {\n        g()\n    }\n}\n",
			tree: []string{"IfStmt\n        ElseExpr\n          CallExpr\n            Ident f\n          Block bare\n            ReturnStmt\n        Block\n          ExprStmt"}},
		{name: "if head else return value", src: "F(): int {\n    if f() else return 0 {\n        g()\n    }\n    return 1\n}\n",
			tree: []string{"IfStmt\n        ElseExpr\n          CallExpr\n            Ident f\n          Block bare\n            ReturnStmt\n              BasicLit Int 0\n        Block"}},
		{name: "if head bind else return", src: "F() {\n    if x := f() else return {\n        use(x)\n    } else {\n        other()\n    }\n}\n",
			tree: []string{"IfStmt\n        BindCond\n          Ident x\n          ElseExpr"}},
		{name: "if head else fail", src: "F(): E!void {\n    if f() else fail MyErr {\n        g()\n    }\n}\n",
			tree: []string{"IfStmt\n        ElseExpr\n          CallExpr\n            Ident f\n          Block bare\n            FailStmt\n              Ident MyErr\n        Block"}},
		{name: "call arg else return before comma", src: "F() {\n    Foo(f() else return, b)\n}\n",
			tree: []string{"CallExpr\n          Ident Foo\n          Arg\n            ElseExpr\n              CallExpr\n                Ident f\n              Block bare\n                ReturnStmt\n          Arg\n            Ident b"}},
		{name: "call arg else return value before comma", src: "F(): int {\n    Foo(f() else return 0, b)\n    return 1\n}\n",
			tree: []string{"Arg\n            ElseExpr\n              CallExpr\n                Ident f\n              Block bare\n                ReturnStmt\n                  BasicLit Int 0\n          Arg\n            Ident b"}},
		{name: "call arg else return before rparen", src: "F() {\n    Foo(f() else return)\n}\n",
			tree: []string{"CallExpr\n          Ident Foo\n          Arg\n            ElseExpr"}},
		{name: "call arg else return before rest zero", src: "F() {\n    x := Foo(a: f() else return, ..zero)\n}\n",
			tree: []string{"CallExpr zero\n          Ident Foo\n          Arg\n            Ident a\n            ElseExpr"}},
		{name: "index else return", src: "F(xs: []int) {\n    y := xs[i() else return]\n}\n",
			tree: []string{"IndexExpr\n          Ident xs\n          ElseExpr\n            CallExpr\n              Ident i\n            Block bare\n              ReturnStmt"}},
		{name: "slice else return", src: "F(xs: []int) {\n    y := xs[i() else return..j() else return]\n}\n",
			tree: []string{"SliceExpr\n          Ident xs\n          ElseExpr"}},
		{name: "paren else return", src: "F() {\n    y := (f() else return) + 1\n}\n",
			tree: []string{"BinaryExpr +\n          ParenExpr\n            ElseExpr"}},
		{name: "array and record else return", src: "F() {\n    xs := [f() else return, 2]\n    r := (a: f() else return, b: 2)\n}\n",
			tree: []string{"ArrayLit\n          ElseExpr", "RecField\n            Ident a\n            ElseExpr"}},
		{name: "match head else return", src: "F() {\n    match f() else return {\n        _ { }\n    }\n}\n",
			tree: []string{"MatchStmt\n        ElseExpr"}},
		{name: "else break outside loop", src: "F() {\n    x := f() else break\n}\n", codes: "E0101", msg: "`break` outside a loop"},
		{name: "else continue outside loop", src: "F() {\n    x := f() else continue\n}\n", codes: "E0101", msg: "`continue` outside a loop"},
		{name: "double else jump", src: "F() {\n    x := f() else return else return\n}\n", codes: "E0101", msg: "one `else` per expression"},
		{name: "block then jump else", src: "F() {\n    x := f() else { return } else return\n}\n", codes: "E0101", msg: "one `else` per expression"},
		{name: "else universe error name", src: "F() {\n    x := f() else Zero return\n}\n", codes: "E0102", msg: "`Zero` is a universe name"},
	})

	// Verify Bare flag and exact span equality between synthesized Block and its jump statement.
	r := parse(t, "F() {\n    for {\n        a := f() else return\n        b := f() else { return }\n        c := f() else fail E\n        d := f() else break\n        e := f() else continue\n    }\n}\n", Options{})
	if len(r.diags) != 0 {
		t.Fatalf("unexpected diagnostics: %v", r.codes())
	}
	var bare, braced int
	ast.Inspect(r.file, func(n ast.Node) bool {
		ee, ok := n.(*ast.ElseExpr)
		if !ok {
			return true
		}
		if ee.Handler.Bare {
			bare++
			if len(ee.Handler.Stmts) != 1 {
				t.Fatalf("bare else block has %d stmts, want 1", len(ee.Handler.Stmts))
			}
			if ee.Handler.Sp != ee.Handler.Stmts[0].Span() {
				t.Errorf("bare block span %v != stmt span %v", ee.Handler.Sp, ee.Handler.Stmts[0].Span())
			}
		} else {
			braced++
		}
		return true
	})
	if bare != 4 || braced != 1 {
		t.Errorf("got %d bare and %d braced else handlers, want 4 and 1", bare, braced)
	}
}
