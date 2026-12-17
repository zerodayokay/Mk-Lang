// Why: End-to-end LSP verification for Mk v0.14 compiler-backed features:
// clean Markdown hover (outside code fences, untruncated docs, substituted
// generics, var/Zero/..zero/flows/loans), stdlib day-0 completion/def,
// interface call implementation, field/variant/interface rename with shorthand
// expansion, dot completion (?T, E!T, impl methods, records, leading dot,
// generic constructors), signature help, semantic tokens, CRLF formatting,
// collision-free inlay hints, and extended code actions.
//
// What: End-to-end JSON-RPC LSP tests in package lsp.
//
// How: Drives the real Server over framed JSON-RPC using the package harness.

package lsp

import (
	"path/filepath"
	"strings"
	"testing"

	"mk/internal/source"
)

func TestLSPV014HoverDefTypeDefImpl(t *testing.T) {
	t.Parallel()
	longDoc := strings.Repeat("Detailed Point documentation paragraph for LSP hover checks. ", 18) // >1000 bytes
	src := `import std.json

/// ` + longDoc + `
/// Tail marker line.
export struct Point {
    export x: int
    export y: int
}

export struct Box[T] {
    export val: T
}

export interface Shape {
    Area(&self): int
}

impl Shape for Point {
    Area(&self): int {
        return self.x * self.y
    }
}

UseShape[S: Shape](s: &S): int {
    return s.Area()
}

export Main(sys: &System) {
    _ = json.ParseDom
    var x := 7
    p := Point(x, ..zero)
    bx := Box[Point](val: p)
    v := bx.val
    var list := List[Point].New(sys.arena)
    list.Push(v).Must()
    z := Zero[Point]()
    _ = UseShape(&z)
}
`
	dir := t.TempDir()
	must(t, writeFile(filepath.Join(dir, "pkg.mk"), "const Package = pkg.Package(name: \"v14\", bins: [pkg.Bin(name: \"v14\", root: \".\")])\n"))
	path := filepath.Join(dir, "main.mk")
	must(t, writeFile(path, src))
	uri := pathURI(path)
	c := start(t)
	c.init(true)
	c.open(uri, src)
	if d := c.diagnostics(uri); len(d.Diagnostics) != 0 {
		t.Fatalf("fixture failed to check: %+v", d.Diagnostics)
	}

	// 1. Clean Markdown hover: untruncated doc prose OUTSIDE ```mk``` fence, zero /// inside fence.
	line, col := lineOf(t, src, "p := Point(x, ..zero)")
	var h hover
	c.result(c.call("textDocument/hover", at(uri, line, col+6)), &h)
	fenceEnd := strings.Index(h.Contents.Value, "\n```\n")
	if fenceEnd < 0 {
		t.Fatalf("Point hover missing closing code fence:\n%s", h.Contents.Value)
	}
	codePart := h.Contents.Value[:fenceEnd]
	prosePart := h.Contents.Value[fenceEnd+5:]
	if strings.Contains(codePart, "///") {
		t.Errorf("code fence contains raw /// comments:\n%s", codePart)
	}
	if !strings.Contains(prosePart, "Tail marker line.") || len(prosePart) < 900 {
		t.Errorf("prose doc truncated or missing tail:\n%s", prosePart)
	}

	// 2. Instantiated generic method hover `list.Push` shows `Point`.
	line, col = lineOf(t, src, "list.Push(v)")
	c.result(c.call("textDocument/hover", at(uri, line, col+5)), &h)
	if !strings.Contains(h.Contents.Value, "Point") {
		t.Errorf("list.Push hover lacks substituted Point:\n%s", h.Contents.Value)
	}

	// 3. `var` local mutability & field shorthand hover on `Point(x, ..zero)`.
	line, col = lineOf(t, src, "Point(x, ..zero)")
	c.result(c.call("textDocument/hover", at(uri, line, col+6)), &h)
	if !strings.Contains(h.Contents.Value, "var") || !strings.Contains(h.Contents.Value, "shorthand") {
		t.Errorf("shorthand var x hover lacks var/shorthand note:\n%s", h.Contents.Value)
	}

	// 4. Go-to-type-definition on generic field `bx.val` jumps to `struct Point`.
	line, col = lineOf(t, src, "v := bx.val")
	var tdLocs []Location
	c.result(c.call("textDocument/typeDefinition", at(uri, line, col+8)), &tdLocs)
	ptLine, _ := lineOf(t, src, "export struct Point")
	if len(tdLocs) == 0 || tdLocs[0].Range.Start.Line != ptLine {
		t.Errorf("typeDefinition on bx.val = %+v, want struct Point on line %d", tdLocs, ptLine)
	}

	// 5. Go-to-implementation on interface call site `s.Area()` jumps to `impl Shape for Point` Area.
	line, col = lineOf(t, src, "return s.Area()")
	var implLocs []Location
	c.result(c.call("textDocument/implementation", at(uri, line, col+9)), &implLocs)
	areaLine, _ := lineOf(t, src, "    Area(&self): int {")
	if len(implLocs) == 0 || implLocs[0].Range.Start.Line != areaLine {
		t.Errorf("implementation on s.Area() = %+v, want Point.Area on line %d", implLocs, areaLine)
	}

	// 6. Embedded stdlib go-to-definition (`json.ParseDom`) works immediately.
	line, col = lineOf(t, src, "json.ParseDom")
	var defLocs []Location
	c.result(c.call("textDocument/definition", at(uri, line, col+5)), &defLocs)
	if len(defLocs) == 0 || !strings.Contains(defLocs[0].URI, "json") {
		t.Errorf("definition on json.ParseDom = %+v, want std/json file", defLocs)
	}
	c.shutdown()
}

func TestLSPV014RefsHighlightsAndShorthandRename(t *testing.T) {
	t.Parallel()
	src := `export struct Point {
    export x: int
    export y: int
}

export interface Shape {
    Area(&self): int
}

impl Shape for Point {
    Area(&self): int {
        return self.x * self.y
    }
}

Measure[S: Shape](s: &S): int {
    return s.Area()
}

ExtractX(p: Point): int {
    Point(x, ..) := p
    return x
}

export Main(sys: &System) {
    var x := 3
    var p := Point(x, y: 4)
    p.x = p.x + 1
    _ = ExtractX(p) + Measure(&p) + p.Area()
}
`
	dir := t.TempDir()
	must(t, writeFile(filepath.Join(dir, "pkg.mk"), "const Package = pkg.Package(name: \"ren\", bins: [pkg.Bin(name: \"ren\", root: \".\")])\n"))
	path := filepath.Join(dir, "main.mk")
	must(t, writeFile(path, src))
	uri := pathURI(path)
	c := start(t)
	c.init(true)
	c.open(uri, src)
	if d := c.diagnostics(uri); len(d.Diagnostics) != 0 {
		t.Fatalf("fixture failed to check: %+v", d.Diagnostics)
	}

	// 1. Document highlights distinguish Read (2) vs Write (3) on `p.x`.
	line, col := lineOf(t, src, "p.x = p.x + 1")
	var hs []documentHighlight
	c.result(c.call("textDocument/documentHighlight", at(uri, line, col+2)), &hs)
	hasRead, hasWrite := false, false
	for _, hl := range hs {
		if hl.Kind == 2 {
			hasRead = true
		}
		if hl.Kind == 3 {
			hasWrite = true
		}
	}
	if !hasRead || !hasWrite {
		t.Errorf("documentHighlight on p.x: want both Read(2) and Write(3), got %+v", hs)
	}

	// 2. Rename struct field `x` -> `nx`: expands shorthand `Point(x, y: 4)` to `Point(nx: x, y: 4)`!
	fLine, fCol := lineOf(t, src, "export x: int")
	rp := at(uri, fLine, fCol+7)
	rp["newName"] = "nx"
	var we workspaceEdit
	c.result(c.call("textDocument/rename", rp), &we)
	expanded := false
	for _, ed := range we.Changes[uri] {
		if ed.NewText == "nx: x" {
			expanded = true
		}
	}
	if !expanded {
		t.Errorf("rename field x->nx did not expand shorthand Point(x) to nx: x: %+v", we.Changes[uri])
	}

	// 3. Rename interface method `Area` -> `Calc` renames interface decl, impl decl, and both call sites!
	aLine, aCol := lineOf(t, src, "return s.Area()")
	rp2 := at(uri, aLine, aCol+9)
	rp2["newName"] = "Calc"
	var we2 workspaceEdit
	c.result(c.call("textDocument/rename", rp2), &we2)
	if len(we2.Changes[uri]) != 4 {
		t.Errorf("rename interface method Area->Calc: got %d edits, want 4 (iface, impl, s.Area, p.Area): %+v", len(we2.Changes[uri]), we2.Changes[uri])
	}
	c.shutdown()
}

func TestLSPV014CompletionsAndSignatureHelp(t *testing.T) {
	t.Parallel()
	src := `import std.json

export struct Point {
    export x: int
    export y: int
}

export struct Pair[T] {
    export first: T
    export second: T
}

export interface Tag {
    Label(&self): str
}

impl Tag for Point {
    Label(&self): str {
        return "pt"
    }
}

export enum Color {
    Red
    Blue
}

export error Oops(code: int)

MakePt(): Point {
    return Point(x: 1, y: 2)
}

FalliblePt(): Oops!Point {
    return Point(x: 1, y: 2)
}

Pick[T: Plain](first: T, second: T): T {
    return first
}

export Main(sys: &System) {
    _ = json.ParseDom
    p := MakePt()
    opt: ?Point = some(p)
    rec := (a: 1, b: "ok")
    c := Color.Red
    _ = opt.IsSome()
    _ = FalliblePt().Must()
    _ = rec.a
    _ = c
    _ = Pick[int](1, 2)
    _ = Point(y: 2, x: 1)
}
`
	dir := t.TempDir()
	must(t, writeFile(filepath.Join(dir, "pkg.mk"), "const Package = pkg.Package(name: \"cmp\", bins: [pkg.Bin(name: \"cmp\", root: \".\")])\n"))
	path := filepath.Join(dir, "main.mk")
	must(t, writeFile(path, src))
	uri := pathURI(path)
	c := start(t)
	c.init(true)
	c.open(uri, src)
	if d := c.diagnostics(uri); len(d.Diagnostics) != 0 {
		t.Fatalf("fixture failed to check: %+v", d.Diagnostics)
	}

	// 1. Embedded std `json.` completion immediately available.
	got := completeAt(t, c, uri, src, "json.ParseDom", 5)
	if _, ok := got["ParseDom"]; !ok {
		t.Errorf("json. completion missing ParseDom (got %d items)", len(got))
	}

	// 2. Chained `MakePt().` offers fields + impl method `Label`.
	v := 2
	tryComp := func(old, rep, anchor string, off int) map[string]completionItem {
		t.Helper()
		txt := strings.Replace(src, old, rep, 1)
		c.change(uri, v, txt)
		v++
		return completeAt(t, c, uri, txt, anchor, off)
	}
	m := tryComp("_ = rec.a", "_ = MakePt().", "_ = MakePt().", len("_ = MakePt()."))
	if _, ok := m["Label"]; !ok {
		t.Errorf("MakePt(). missing impl method Label")
	}
	if _, ok := m["x"]; !ok {
		t.Errorf("MakePt(). missing field x")
	}

	// 3. `?Point` offers IsSome/IsNone/Must, NOT Point.x.
	m = tryComp("_ = opt.IsSome()", "_ = opt.", "_ = opt.", len("_ = opt."))
	for _, want := range []string{"IsSome", "IsNone", "Must"} {
		if _, ok := m[want]; !ok {
			t.Errorf("?Point completion missing %s", want)
		}
	}
	if _, leaked := m["x"]; leaked {
		t.Errorf("?Point completion leaked Point.x")
	}

	// 4. `Oops!Point` dot completion: offers Must, NOT Point.x.
	m = tryComp("_ = FalliblePt().Must()", "_ = FalliblePt().", "_ = FalliblePt().", len("_ = FalliblePt()."))
	if _, ok := m["Must"]; !ok {
		t.Errorf("E!Point completion missing Must")
	}
	if _, leaked := m["x"]; leaked {
		t.Errorf("E!Point completion leaked Point.x")
	}

	// 5. Generic construction `Pair[int](` offers substituted field `first` + `..zero`.
	m = tryComp("_ = c", "_ = Pair[int](", "_ = Pair[int](", len("_ = Pair[int]("))
	if _, ok := m["first"]; !ok {
		t.Errorf("Pair[int]( missing field first")
	}
	if _, ok := m["..zero"]; !ok {
		t.Errorf("Pair[int]( missing ..zero")
	}

	// Restore clean buffer and verify signatureHelp on generic call & named constructor.
	c.change(uri, v, src)
	c.diagnostics(uri)
	line, col := lineOf(t, src, "Pick[int](1, 2)")
	var sh signatureHelp
	c.result(c.call("textDocument/signatureHelp", at(uri, line, col+len("Pick[int](1, "))), &sh)
	if len(sh.Signatures) == 0 || sh.ActiveParameter != 1 || !strings.Contains(sh.Signatures[0].Label, "second: int") {
		t.Errorf("signatureHelp on Pick[int](1, 2): %+v", sh)
	}
	line, col = lineOf(t, src, "Point(y: 2, x: 1)")
	c.result(c.call("textDocument/signatureHelp", at(uri, line, col+len("Point(y: 2, x: "))), &sh)
	if len(sh.Signatures) == 0 || sh.ActiveParameter != 0 {
		t.Errorf("signatureHelp on Point(y: 2, x: 1): want activeParameter=0 (x), got %+v", sh)
	}
	c.shutdown()
}

func TestLSPV014SemTokCRLFInlaysAndActions(t *testing.T) {
	t.Parallel()
	// 1. Semantic tokens: local `Code` and `Client` must NOT collide with std types; `.Red` is enumMember.
	semSrc := `export enum Color {
    Red
    Blue
}

export interface Draw {
    Paint(&self): int
}

export struct Canvas {
    export id: int
}

impl Draw for Canvas {
    Paint(&self): int {
        code := self.id
        client := code + 1
        return client
    }
}

export Main(sys: &System) {
    c := Color.Red
    match c {
        .Red {
            _ = Canvas(id: 1).Paint()
        }
        .Blue {}
    }
}
`
	dir := t.TempDir()
	must(t, writeFile(filepath.Join(dir, "pkg.mk"), "const Package = pkg.Package(name: \"misc\", bins: [pkg.Bin(name: \"misc\", root: \".\")])\n"))
	path := filepath.Join(dir, "main.mk")
	must(t, writeFile(path, semSrc))
	uri := pathURI(path)
	c := start(t)
	c.init(true)
	c.open(uri, semSrc)
	if d := c.diagnostics(uri); len(d.Diagnostics) != 0 {
		t.Fatalf("semSrc failed to check: %+v", d.Diagnostics)
	}
	var st semanticTokens
	c.result(c.call("textDocument/semanticTokens/full", doc(uri)), &st)
	toks := decodeTokens(st.Data)
	lCode, cCode := lineOf(t, semSrc, "client := code + 1")
	if got, ok := toks[[2]int{lCode, cCode + len("client := ")}]; !ok || got[1] != int(classVariable) {
		t.Errorf("impl local code got %v (ok %v), want classVariable (%d)", got, ok, classVariable)
	}
	lRed, cRed := lineOf(t, semSrc, ".Red {")
	if got, ok := toks[[2]int{lRed, cRed + 1}]; !ok || got[1] != int(classEnumMember) {
		t.Errorf(".Red got %v (ok %v), want classEnumMember (%d)", got, ok, classEnumMember)
	}

	// 2. CRLF preservation in textDocument/formatting.
	crlfSrc := "export Main(sys: &System) {\r\n    x:=1+2\r\n    _ = x\r\n}\r\n"
	c.change(uri, 2, crlfSrc)
	var edits []textEdit
	c.result(c.call("textDocument/formatting", doc(uri)), &edits)
	if len(edits) != 1 || !strings.Contains(edits[0].NewText, "\r\n") || strings.Contains(strings.ReplaceAll(edits[0].NewText, "\r\n", ""), "\n") {
		t.Errorf("formatting did not preserve CRLF: %+v", edits)
	}

	// 3. Inlay hints: no cache collision across `x: Foo` vs `x: Bar`, generic call hints, and for/else/destructure type hints.
	inlaySrc := `export struct Foo {
    export n: int
}
Foo.Run(&self, alpha: int): int { return self.n + alpha }

export struct Bar {
    export n: int
}
Bar.Run(&self, beta: int): int { return self.n + beta }

Pick[T: Plain](first: T, second: T): T { return first }

UseFoo(x: Foo): int { return x.Run(1) }
UseBar(x: Bar): int { return x.Run(2) }

export Main(sys: &System) {
    _ = UseFoo(Foo(n: 1))
    _ = UseBar(Bar(n: 2))
    _ = Pick[int](10, 20)
    xs := [1, 2]
    for item in xs {
        _ = item
    }
    Foo(n: fv) := Foo(n: 3)
    _ = fv
}
`
	c.change(uri, 3, inlaySrc)
	if d := c.diagnostics(uri); len(d.Diagnostics) != 0 {
		t.Fatalf("inlaySrc failed to check: %+v", d.Diagnostics)
	}
	var hints []inlayHint
	c.result(c.call("textDocument/inlayHint", map[string]any{
		"textDocument": map[string]any{"uri": uri},
		"range":        map[string]any{"start": pos(0, 0), "end": pos(100, 0)},
	}), &hints)
	wantHints := map[string]bool{"alpha:": false, "beta:": false, "first:": false, "second:": false}
	forItemTyped, destructTyped := false, false
	itemLine, _ := lineOf(t, inlaySrc, "for item in xs")
	destLine, _ := lineOf(t, inlaySrc, "Foo(n: fv) :=")
	for _, ih := range hints {
		if _, tracked := wantHints[ih.Label]; tracked && ih.Kind == inlayParameter {
			wantHints[ih.Label] = true
		}
		if ih.Kind == inlayType && ih.Position.Line == itemLine && ih.Label == ": int" {
			forItemTyped = true
		}
		if ih.Kind == inlayType && ih.Position.Line == destLine && ih.Label == ": int" {
			destructTyped = true
		}
	}
	for lbl, ok := range wantHints {
		if !ok {
			t.Errorf("inlayHints missing parameter hint %q: %+v", lbl, hints)
		}
	}
	if !forItemTyped || !destructTyped {
		t.Errorf("inlayHints missing for/destructure type hints (for=%v destruct=%v): %+v", forItemTyped, destructTyped, hints)
	}

	// 4. Code actions: context.only filtering + fillMatchAction on `?T` with non-local scrutinee `MakeOpt()`.
	actSrc := `MakeOpt(): ?int {
    return some(1)
}

export Main(sys: &System) {
    match MakeOpt() {
    }
}
`
	c.change(uri, 4, actSrc)
	c.diagnostics(uri)
	mLine, _ := lineOf(t, actSrc, "match MakeOpt()")
	var acts []codeAction
	c.result(c.call("textDocument/codeAction", map[string]any{
		"textDocument": map[string]any{"uri": uri},
		"range":        map[string]any{"start": pos(mLine, 0), "end": pos(mLine, 20)},
		"context":      map[string]any{"only": []string{"quickfix"}},
	}), &acts)
	foundFill := false
	for _, a := range acts {
		if a.Kind != "quickfix" {
			t.Errorf("context.only=[quickfix] returned action with kind %q", a.Kind)
		}
		if strings.HasPrefix(a.Title, "Fill match arms") && a.Edit != nil {
			for _, eds := range a.Edit.Changes {
				for _, ed := range eds {
					if strings.Contains(ed.NewText, "some(v)") && strings.Contains(ed.NewText, "none") {
						foundFill = true
					}
				}
			}
		}
	}
	if !foundFill {
		t.Errorf("fillMatchAction did not fill some(v)/none for match MakeOpt(): %+v", acts)
	}
	c.shutdown()
}

func TestLSPV014AdversarialFixes(t *testing.T) {
	t.Parallel()

	// [C2, C3, M10] Rename in fields loop, record shorthand, array destructure, and sibling collision refusal.
	t.Run("rename shorthand, array destructure, fields loop, and sibling collisions", func(t *testing.T) {
		t.Parallel()
		src := `export struct Point {
    export x: int
    export y: int
}

export struct Pair {
    export a: Point
    export b: Point
}

export enum Color {
    Red
    Blue
}

Point.Area(&self): int {
    return self.x * self.y
}

Point.Perim(&self): int {
    return 2 * (self.x + self.y)
}

export Main(sys: &System) {
    _ = sys
    p := Pair(a: Point(x: 1, y: 2), b: Point(x: 3, y: 4))
    var acc := 0
    for _, f in fields(&p) {
        acc += f.x
    }
    rx := 5
    ry := 6
    rec := (rx, ry)
    arr := [7, 8]
    [ax, ay] := arr
    _ = ax + ay
    _ = (acc, rec, c: Color.Red, a1: p.a.Area(), a2: p.a.Perim())
}
`
		dir := t.TempDir()
		must(t, writeFile(filepath.Join(dir, "pkg.mk"), "const Package = pkg.Package(name: \"adv\", bins: [pkg.Bin(name: \"adv\", root: \".\")])\n"))
		path := filepath.Join(dir, "main.mk")
		must(t, writeFile(path, src))
		uri := pathURI(path)
		c := start(t)
		c.init(true)
		c.open(uri, src)
		if d := c.diagnostics(uri); len(d.Diagnostics) != 0 {
			t.Fatalf("fixture failed to check: %+v", d.Diagnostics)
		}

		// 1. Rename record shorthand local `rx` -> `nrx` expands `(rx, ry)` to `(rx: nrx, ry)`.
		line, col := lineOf(t, src, "rx := 5")
		var we workspaceEdit
		c.result(c.call("textDocument/rename", map[string]any{
			"textDocument": map[string]any{"uri": uri},
			"position":     pos(line, col),
			"newName":      "nrx",
		}), &we)
		gotRec := applyEdits(src, we.Changes[uri])
		if !strings.Contains(gotRec, "rec := (rx: nrx, ry)") {
			t.Errorf("record shorthand rename produced:\n%s", gotRec)
		}

		// 2. Rename array destructure `[ax, ay] := arr` `ax` -> `nax` becomes `[nax, ay] := arr` (NOT `[ax: nax, ay]`).
		line, col = lineOf(t, src, "[ax, ay] := arr")
		we = workspaceEdit{}
		c.result(c.call("textDocument/rename", map[string]any{
			"textDocument": map[string]any{"uri": uri},
			"position":     pos(line, col+1),
			"newName":      "nax",
		}), &we)
		gotArr := applyEdits(src, we.Changes[uri])
		if !strings.Contains(gotArr, "[nax, ay] := arr") || strings.Contains(gotArr, "ax: nax") {
			t.Errorf("array destructure rename produced:\n%s", gotArr)
		}

		// 3. Rename `Point.x` -> `px` updates `f.x` inside `fields(&p)` loop.
		line, col = lineOf(t, src, "export x: int")
		we = workspaceEdit{}
		c.result(c.call("textDocument/rename", map[string]any{
			"textDocument": map[string]any{"uri": uri},
			"position":     pos(line, col+7),
			"newName":      "px",
		}), &we)
		gotField := applyEdits(src, we.Changes[uri])
		if !strings.Contains(gotField, "acc += f.px") {
			t.Errorf("fields loop field rename missed f.x:\n%s", gotField)
		}

		// 4. [M10] Sibling collision checks refuse field `x` -> `y`, variant `Red` -> `Blue`, method `Area` -> `Perim`.
		checkCollision := func(anchor string, colOff int, newName string) {
			t.Helper()
			l, ch := lineOf(t, src, anchor)
			r := c.call("textDocument/rename", map[string]any{
				"textDocument": map[string]any{"uri": uri},
				"position":     pos(l, ch+colOff),
				"newName":      newName,
			})
			if r.Error == nil {
				t.Errorf("rename %q -> %q succeeded, want sibling collision error", anchor, newName)
			}
		}
		checkCollision("export x: int", 7, "y")
		checkCollision("    Red", 4, "Blue")
		checkCollision("Point.Area(&self)", 6, "Perim")
		c.shutdown()
	})

	// [H8] fillMatchAction on expression (`v := match ...`) and single-line `match opt {}`.
	t.Run("fillMatchAction expression and single-line", func(t *testing.T) {
		t.Parallel()
		src := `MakeOpt(): ?int {
    return some(1)
}

export Main(sys: &System) {
    _ = sys
    a := match MakeOpt() {}
    b := match MakeOpt() {
    }
    _ = (a, b)
}
`
		dir := t.TempDir()
		must(t, writeFile(filepath.Join(dir, "pkg.mk"), "const Package = pkg.Package(name: \"fill\", bins: [pkg.Bin(name: \"fill\", root: \".\")])\n"))
		path := filepath.Join(dir, "main.mk")
		must(t, writeFile(path, src))
		uri := pathURI(path)
		c := start(t)
		c.init(true)
		c.open(uri, src)
		c.diagnostics(uri)

		checkFill := func(anchor string) string {
			t.Helper()
			l, _ := lineOf(t, src, anchor)
			var acts []codeAction
			c.result(c.call("textDocument/codeAction", map[string]any{
				"textDocument": map[string]any{"uri": uri},
				"range":        map[string]any{"start": pos(l, 0), "end": pos(l, 30)},
				"context":      map[string]any{"only": []string{"quickfix"}},
			}), &acts)
			for _, a := range acts {
				if strings.HasPrefix(a.Title, "Fill match arms") && a.Edit != nil {
					return applyEdits(src, a.Edit.Changes[uri])
				}
			}
			t.Fatalf("no Fill match arms action for %q: %+v", anchor, acts)
			return ""
		}
		gotSingle := checkFill("a := match MakeOpt() {}")
		if !strings.Contains(gotSingle, "    a := match MakeOpt() {\n        some(v) {\n        }\n        none {\n        }\n    }\n") {
			t.Errorf("single-line expression fillMatchAction produced:\n%s", gotSingle)
		}
		gotMulti := checkFill("b := match MakeOpt() {")
		if !strings.Contains(gotMulti, "    b := match MakeOpt() {\n        some(v) {\n        }\n        none {\n        }\n    }\n") {
			t.Errorf("multi-line expression fillMatchAction produced:\n%s", gotMulti)
		}
		c.shutdown()
	})

	// [H9] BOM exactSpanLoc (no double-shift) & BOM inlay hint on line 0.
	t.Run("BOM exactSpanLoc and line-0 inlay hint", func(t *testing.T) {
		t.Parallel()
		bomSrc := "\ufeffexport Run() { for item in [1, 2] { _ = item } }\nexport Main(sys: &System) {\n    _ = sys\n    Run()\n}\n"
		dir := t.TempDir()
		must(t, writeFile(filepath.Join(dir, "pkg.mk"), "const Package = pkg.Package(name: \"bom\", bins: [pkg.Bin(name: \"bom\", root: \".\")])\n"))
		path := filepath.Join(dir, "main.mk")
		must(t, writeFile(path, bomSrc))
		uri := pathURI(path)
		c := start(t)
		c.init(false) // UTF-16 encoding: BOM is 1 UTF-16 code unit on line 0
		c.open(uri, bomSrc)
		if d := c.diagnostics(uri); len(d.Diagnostics) != 0 {
			t.Fatalf("BOM fixture failed: %+v", d.Diagnostics)
		}
		// Verify exactSpanLoc fallback (x == nil) does not double-subtract BOM on line 0
		// for both UTF-16 and UTF-8 position encodings.
		srv := &Server{docs: newStore(), roots: map[string]*root{}}
		srv.docs.open(uri, path, 1, bomSrc)
		r := srv.rootOfPath(path)
		loc16, ok := srv.exactSpanLoc(r, nil,
			source.Position{Path: "main.mk", LineCol: source.LineCol{Line: 1, Col: 8}},
			source.Position{Path: "main.mk", LineCol: source.LineCol{Line: 1, Col: 11}},
		)
		// "export " is 7 chars; + 1 UTF-16 BOM = character 8..11 ("Run").
		if !ok || loc16.Range.Start.Line != 0 || loc16.Range.Start.Character != 8 || loc16.Range.End.Character != 11 {
			t.Errorf("BOM UTF-16 exactSpanLoc = ok=%v %+v, want line 0 chars 8..11", ok, loc16)
		}
		srv.utf8.Store(true)
		loc8, ok := srv.exactSpanLoc(r, nil,
			source.Position{Path: "main.mk", LineCol: source.LineCol{Line: 1, Col: 8}},
			source.Position{Path: "main.mk", LineCol: source.LineCol{Line: 1, Col: 11}},
		)
		// "export " is 7 bytes; + 3 UTF-8 BOM bytes = character 10..13 ("Run").
		if !ok || loc8.Range.Start.Line != 0 || loc8.Range.Start.Character != 10 || loc8.Range.End.Character != 13 {
			t.Errorf("BOM UTF-8 exactSpanLoc = ok=%v %+v, want line 0 chars 10..13", ok, loc8)
		}
		// Verify line-0 `for item in [1, 2]` gets its `: int` inlay hint.
		var hints []inlayHint
		c.result(c.call("textDocument/inlayHint", map[string]any{
			"textDocument": map[string]any{"uri": uri},
			"range":        map[string]any{"start": pos(0, 0), "end": pos(2, 0)},
		}), &hints)
		foundItemHint := false
		for _, ih := range hints {
			if ih.Kind == inlayType && ih.Label == ": int" && ih.Position.Line == 0 {
				foundItemHint = true
			}
		}
		if !foundItemHint {
			t.Errorf("missing line-0 BOM inlay hint for `item`: %+v", hints)
		}
		c.shutdown()
	})

	// [M8, M11, L3] Semantic tokens for `&self` + local named `from`, hover `*module*` / fence, and `rb"`/`br"` lexing.
	t.Run("semtok self and local from, hover markdown, and rb/br lex", func(t *testing.T) {
		t.Parallel()
		src := `export struct Box {
    export n: int
}

Box.Read(&self): int {
    from := self.n
    return from
}

export Main(sys: &System) {
    _ = sys
    _ = Box(n: 1).Read()
}
`
		dir := t.TempDir()
		must(t, writeFile(filepath.Join(dir, "pkg.mk"), "const Package = pkg.Package(name: \"sem2\", bins: [pkg.Bin(name: \"sem2\", root: \".\")])\n"))
		path := filepath.Join(dir, "main.mk")
		must(t, writeFile(path, src))
		uri := pathURI(path)
		c := start(t)
		c.init(true)
		c.open(uri, src)
		if d := c.diagnostics(uri); len(d.Diagnostics) != 0 {
			t.Fatalf("sem2 fixture failed: %+v", d.Diagnostics)
		}
		var st semanticTokens
		c.result(c.call("textDocument/semanticTokens/full", map[string]any{
			"textDocument": map[string]any{"uri": uri},
		}), &st)
		type decodedTok struct{ line, col, length, typ int }
		var dec []decodedTok
		ln, ch := 0, 0
		for i := 0; i+4 < len(st.Data); i += 5 {
			dl, dc := int(st.Data[i]), int(st.Data[i+1])
			if dl > 0 {
				ln += dl
				ch = dc
			} else {
				ch += dc
			}
			dec = append(dec, decodedTok{ln, ch, int(st.Data[i+2]), int(st.Data[i+3])})
		}
		selfLine, selfCol := lineOf(t, src, "Box.Read(&self)")
		selfCol += strings.Index("Box.Read(&self)", "self")
		fromLine, fromCol := lineOf(t, src, "from := self.n")
		gotSelfParam, gotFromVar := false, false
		for _, dt := range dec {
			if dt.line == selfLine && dt.col == selfCol && dt.length == 4 && dt.typ == int(classParameter) {
				gotSelfParam = true
			}
			if dt.line == fromLine && dt.col == fromCol && dt.length == 4 && dt.typ == int(classVariable) {
				gotFromVar = true
			}
		}
		if !gotSelfParam {
			t.Errorf("missing classParameter token for &self at %d:%d in %+v", selfLine, selfCol, dec)
		}
		if !gotFromVar {
			t.Errorf("local `from` at %d:%d was not classified as classVariable (likely shadowed by classFlow): %+v", fromLine, fromCol, dec)
		}
		// Hover module formatting uses inline code `*module* \`...\`` and dynamic fence helper works.
		bLine, bCol := lineOf(t, src, "Box(n: 1)")
		var h hover
		c.result(c.call("textDocument/hover", at(uri, bLine, bCol)), &h)
		if !strings.Contains(h.Contents.Value, "*module* `main`") {
			t.Errorf("hover missing `*module* main`:\n%s", h.Contents.Value)
		}
		if got := markdownFence("hello ``` world"); got != "````" {
			t.Errorf("markdownFence with triple backticks = %q, want 4 backticks", got)
		}
		// [L3] rb"..." and br"..." scan as single raw string tokens.
		for _, lit := range []string{`rb"C:\a\"`, `br"C:\b\"`} {
			toks := scan(lit)
			if len(toks) != 1 || toks[0].Kind != tString || toks[0].End != len(lit) {
				t.Errorf("scan(%s) = %+v, want single tString covering full literal", lit, toks)
			}
		}
		c.shutdown()
	})
}
