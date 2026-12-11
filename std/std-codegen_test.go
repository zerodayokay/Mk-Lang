// Why: std.codegen, the extended core_gen.mk reflection API, derive: skip, and
// json: directives span compile-time generation through native codegen.
//
// What: end-to-end tests for std.codegen helpers, all new reflection methods
// and TypeKinds, derive: skip on structs and enums, and json: directives.
//
// How: builds and runs Mk programs against the live standard library with
// runProgram, checkTree, and newDynRoot.

package std

import (
	"strings"
	"testing"
)

func TestCodegenHelpersRuntime(t *testing.T) {
	t.Parallel()
	src := `import std.codegen

export Main(sys: &System): OutOfMemory|WriteError!void {
    s1 := try codegen.Snake(sys.arena, "HTTPGet")
    s2 := try codegen.Snake(sys.arena, "ReadAt")
    s3 := try codegen.Snake(sys.arena, "ID")
    p1 := try codegen.Pascal(sys.arena, "http_get")
    k1 := codegen.IsKeyword("gen")
    k2 := codegen.IsKeyword("hello")
    id1 := try codegen.SafeIdent(sys.arena, "type")
    id2 := try codegen.SafeIdent(sys.arena, "count")
    doc := "Human prose.\n  json_name: ignore\n  json: \"content-type\", optional  \n"
    d1 := codegen.Directive(doc, "json") else { "missing" }
    d2 := codegen.Directive(doc, "derive") else { "none" }
    try sys.Print("{s1}|{s2}|{s3}|{p1}|{k1}|{k2}|{id1}|{id2}|{d1}|{d2}\n", (s1, s2, s3, p1, k1, k2, id1, id2, d1, d2))
}
`
	wantRun(t, runProgram(t, src), 0, "http_get|read_at|id|HttpGet|true|false|type_|count|\"content-type\", optional|none\n")
}

func TestCodegenReflectEndToEnd(t *testing.T) {
	t.Parallel()
	r := newDynRoot(t, nil)
	r.write(t, "pkg.mk", dynPkg)
	r.write(t, "lib/lib.mk", `import std.codegen

export EmitSummary(g: mut Gen, iface_t: Type, st_t: Type, enum_t: Type, wide_t: Type, fn_t: Type, arr_t: Type, buf_t: Type) {
    a := g.Arena()
    var t := Text.New(a)
    // Type.Doc & Type.Kind
    t.Push(st_t.Doc()).Must()
    t.Push("|").Must()
    // Method.Doc, TypeKind.SelfType, Type.IsMut, TypeKind.Void, Method.Result
    for m in iface_t.Methods() {
        t.Push(m.Name()).Must()
        t.Push(":").Must()
        t.Push(m.Doc()).Must()
        t.Push(":").Must()
        for p in m.Params() {
            pk := p.Type().Kind()
            if pk == TypeKind.SelfType {
                t.Push("self").Must()
            } else if pk == TypeKind.Ref && p.Type().Elem().Kind() == TypeKind.SelfType {
                t.Push("&self").Must()
            } else if p.Type().IsMut() {
                t.Push("mut").Must()
            } else {
                t.Push("val").Must()
            }
            t.Push(",").Must()
        }
        res := m.Result()
        if res.Kind() == TypeKind.Void {
            t.Push("void").Must()
        } else if res.Kind() == TypeKind.SelfType {
            t.Push("Self").Must()
        } else {
            t.Push(res.Text()).Must()
        }
        t.Push(";").Must()
    }
    // Variant.Discr & Variant.Doc (positive, implicit, negative)
    for v in enum_t.Variants() {
        t.Push(v.Name()).Must()
        t.Push("=").Must()
        match v.Discr() {
            some(d) {
                t.Push(a.Fmt("{d}", (d)).Must()).Must()
            }
            none {
                t.Push("none").Must()
            }
        }
        t.Push("(").Must()
        t.Push(v.Doc()).Must()
        t.Push(")").Must()
    }
    // Overflowing u64 discriminant -> none
    for v in wide_t.Variants() {
        t.Push("|wide=").Must()
        match v.Discr() {
            some(_) {
                t.Push("some").Must()
            }
            none {
                t.Push("none").Must()
            }
        }
    }
    // Type.FnParams, Type.FnResult, Type.FnError
    t.Push("|fn:").Must()
    for p in fn_t.FnParams() {
        t.Push(p.Name()).Must()
        t.Push(p.Type().Text()).Must()
        if p.Type().IsMut() {
            t.Push("(mut)").Must()
        }
        t.Push(",").Must()
    }
    if fn_t.FnResult().Kind() == TypeKind.Void {
        t.Push("->void").Must()
    }
    match fn_t.FnError() {
        some(et) {
            t.Push("!").Must()
            t.Push(et.Text()).Must()
        }
        none {}
    }
    // Type.ArrayLen & Type.ConstArgs
    t.Push(a.Fmt("|arr={n}", (n: arr_t.ArrayLen())).Must()).Must()
    cs := buf_t.ConstArgs()
    t.Push(a.Fmt("|const={a},{b}", (a: cs[0], b: cs[1])).Must()).Must()
    // Struct inherent Method.Doc and std.codegen.Directive
    for m in st_t.Methods() {
        t.Push("|stmeth=").Must()
        t.Push(m.Name()).Must()
        t.Push(":").Must()
        t.Push(m.Doc()).Must()
    }
    match codegen.Directive(st_t.Fields()[0].Doc(), "json") {
        some(dir) {
            t.Push("|dir=").Must()
            t.Push(dir).Must()
        }
        none {}
    }
    s := a.Dup(t.Str()).Must()
    g.Emit(quote {
        export Summary(): str {
            return $(g.Str(s))
        }
    })
}
`)
	r.write(t, "app/app.mk", `import lib

export error Boom

export interface Service {
    /// Ping doc
    Ping(&self, other: &Self): Self
    /// Mutate doc
    Fill(mut self, buf: mut []u8): int
}

/// Box doc
export struct Boxed {
    /// json: "v"
    export val: int
}

/// Read value doc
export Boxed.Read(&self): int {
    return self.val
}

export enum Code: i64 {
    /// Negative code
    Neg = -5
    Auto
    /// Explicit forty-two
    Answer = 42
}

export enum Wide: u64 {
    Huge = 18446744073709551615
}

export struct Matrix[T, const R: int, const C: int] {
    data: [4]T
}

type Callback = fn(int, mut []u8): Boom!void
type Fixed = [4]u8
type Mat = Matrix[i32, 3, -4]

gen lib.EmitSummary(Service, Boxed, Code, Wide, Callback, Fixed, Mat)

export Main(sys: &System): WriteError!void {
    try sys.Print("{s}\n", (s: Summary()))
}
`)
	out, status := r.mk(t, "run", ".")
	if status != 0 {
		t.Fatalf("mk run: exit %d\n%s", status, out)
	}
	want := "Box doc|Ping:Ping doc:&self,Self;Fill:Mutate doc:mut,int;Neg=-5(Negative code)Auto=-4()Answer=42(Explicit forty-two)|wide=none|fn:int,mut []u8(mut),->void!Boom|arr=4|const=3,-4|stmeth=Read:Read value doc|dir=\"v\""
	if !strings.Contains(out, want) {
		t.Fatalf("got:\n%s\nwant substring:\n%s", out, want)
	}
}

func TestDeriveSkipDirective(t *testing.T) {
	t.Parallel()
	src := `import std.derive

struct Record {
    id: int
    /// derive: skip
    hits: int
}

enum Event {
    Tick(
        seq: int,
        /// derive: skip
        ts: i64,
    )
    Empty(
        /// derive: skip
        note: str,
    )
}

gen derive.Eq(Record)
gen derive.Hash(Record)
gen derive.Format(Record)
gen derive.Eq(Event)
gen derive.Hash(Event)
gen derive.Format(Event)

export Main(sys: &System): OutOfMemory|WriteError!void {
    r1 := Record(id: 1, hits: 10)
    r2 := Record(id: 1, hits: 99)
    e1 := Event.Tick(seq: 7, ts: 100)
    e2 := Event.Tick(seq: 7, ts: 200)
    o1 := Event.Empty(note: "a")
    o2 := Event.Empty(note: "b")
    var m: Map[Record, int] = Map[Record, int].New(sys.arena)
    try m.Set(r1, 42)
    got := match m.Get(&r2) {
        some(p) { *p }
        none { -1 }
    }
    try sys.Print("{re}|{r1}|{ee}|{e1}|{oe}|{o1}\n", (re: r1.Eq(&r2), r1, ee: e1.Eq(&e2), e1, oe: o1.Eq(&o2), o1))
    try sys.Print("{got}\n", (got))
}
`
	wantRun(t, runProgram(t, src), 0, "true|Record(id: 1)|true|Tick(seq: 7)|true|Empty\n42\n")

	bad := `import std.derive
struct Bad {
    /// derive: bogus
    x: int
}
gen derive.Eq(Bad)
`
	out, status := checkTree(t, nil, bad)
	if status == 0 || !strings.Contains(out, "E0903") {
		t.Fatalf("expected E0903 for bogus derive directive, exit=%d\n%s", status, out)
	}
}

func TestJsonDirectives(t *testing.T) {
	t.Parallel()
	src := `import std.json

export struct Headers {
    /// json: "content-type"
    export content_type: str
    /// json: "cache-control", optional
    export cache_control: ?str
    /// json: skip
    seen_at: int
    /// json: "extra", skip
    export skipped_pub: bool
}

export plain view struct AllOptional {
    /// json: optional
    export a: ?int
    /// json: skip
    b: str
}

export enum Outcome {
    /// json: "ok"
    Ok
    /// json: "err"
    Fail(
        /// json: "msg"
        message: str,
        /// json: "opt", optional
        code: ?int,
        /// json: skip
        trace: i64,
    )
    /// json: "silent"
    Hidden(
        /// json: skip
        internal: int,
    )
}

gen json.Codec(Headers)
gen json.Codec(AllOptional)
gen json.Codec(Outcome)
gen json.DomCodec(Headers)
gen json.DomCodec(Outcome)

export Main(sys: &System): OutOfMemory|WriteError|json.Error!void {
    v1 := try json.ParseDom(sys.arena, "{\"content-type\":\"text/plain\",\"seen_at\":99}")
    h1 := try Headers.FromDom(sys.arena, &v1)
    var o1 := Text.New(sys.arena)
    var w1 := o1.Writer()
    try h1.FormatJson(mut w1)

    v2 := try json.ParseDom(sys.arena, "{\"content-type\":\"text/html\",\"cache-control\":\"no-store\"}")
    h2 := try Headers.FromDom(sys.arena, &v2)
    var o2 := Text.New(sys.arena)
    var w2 := o2.Writer()
    try h2.FormatJson(mut w2)

    ao := AllOptional(a: none, b: "hidden")
    var o3 := Text.New(sys.arena)
    var w3 := o3.Writer()
    try ao.FormatJson(mut w3)

    sv := try json.ParseDom(sys.arena, "\"ok\"")
    st := try Outcome.FromDom(sys.arena, &sv)
    var o4 := Text.New(sys.arena)
    var w4 := o4.Writer()
    try st.FormatJson(mut w4)

    fv := try json.ParseDom(sys.arena, "{\"err\":{\"msg\":\"bad\"}}")
    ft := try Outcome.FromDom(sys.arena, &fv)
    var o5 := Text.New(sys.arena)
    var w5 := o5.Writer()
    try ft.FormatJson(mut w5)

    hv := Outcome.Hidden(internal: 9)
    var o6 := Text.New(sys.arena)
    var w6 := o6.Writer()
    try hv.FormatJson(mut w6)

    try sys.Print("{a}|{seen}|{b}|{c}|{d}|{e}|{f}\n", (a: o1.Str(), seen: h1.seen_at, b: o2.Str(), c: o3.Str(), d: o4.Str(), e: o5.Str(), f: o6.Str()))
}
`
	wantRun(t, runProgram(t, src), 0, "{\"content-type\":\"text/plain\"}|0|{\"content-type\":\"text/html\",\"cache-control\":\"no-store\"}|{}|\"ok\"|{\"err\":{\"msg\":\"bad\"}}|{\"silent\":{}}\n")

	for _, c := range []struct {
		name string
		src  string
	}{
		{"optional-non-opt", "import std.json\nexport struct S {\n/// json: optional\nexport n: int\n}\ngen json.Codec(S)\n"},
		{"skip-slice", "import std.json\nexport struct S {\n/// json: skip\nexport xs: []int\n}\ngen json.Codec(S)\n"},
		{"unknown-opt", "import std.json\nexport struct S {\n/// json: unknown_opt\nexport n: int\n}\ngen json.Codec(S)\n"},
		{"variant-skip", "import std.json\nexport enum E {\n/// json: skip\nA\n}\ngen json.Codec(E)\n"},
	} {
		t.Run(c.name, func(t *testing.T) {
			t.Parallel()
			out, status := checkTree(t, nil, c.src)
			if status == 0 || !strings.Contains(out, "E0903") {
				t.Fatalf("%s: expected E0903, exit=%d\n%s", c.name, status, out)
			}
		})
	}
}
