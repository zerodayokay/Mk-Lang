package syntax

import (
	"testing"

	"mk/internal/ast"
	"mk/internal/source"
)

func TestParseGPUAndShaderModifiers(t *testing.T) {
	t.Parallel()
	src := `
gpu Helper(x: f32): f32 {
    return x
}

export gpu Vec3f.Dot(self, o: Vec3f): f32 {
    return self.x
}

shader compute(64, 1, 1) Double(x: u32) {
}

export shader compute(N, 1, 1) Reduce[const N: int](x: u32) {
}

shader vertex TriVert(id: u32): f32 {
    return 0.0
}

export shader fragment TriFrag(c: f32): f32 {
    return c
}

gpu(x: int): int {
    return x
}

shader(x: int): int {
    return x
}

gpu.Method(self) {
}

shader.Method(self) {
}
`
	sm := source.NewSourceMap()
	f := sm.Add("gpu.mk", []byte(src))
	in := source.NewInterner()
	file, ds := ParseFile(f, in, Options{})
	if len(ds) != 0 {
		t.Fatalf("unexpected diagnostics: %+v", ds)
	}
	if err := ast.Validate(file, src); err != nil {
		t.Fatalf("ast.Validate failed: %v", err)
	}
	if len(file.Items) != 10 {
		t.Fatalf("got %d items, want 10", len(file.Items))
	}

	f0 := file.Items[0].(*ast.FuncDecl)
	if !f0.GPU || f0.Shader != nil || in.Str(f0.Sig.Name.Name.Name) != "Helper" {
		t.Fatalf("item 0: got GPU=%v Shader=%v Name=%q", f0.GPU, f0.Shader, in.Str(f0.Sig.Name.Name.Name))
	}
	f1 := file.Items[1].(*ast.FuncDecl)
	if !f1.GPU || !f1.Export || f1.Sig.Name.Owner == nil || in.Str(f1.Sig.Name.Owner.Name) != "Vec3f" {
		t.Fatalf("item 1: got GPU=%v Export=%v Owner=%v", f1.GPU, f1.Export, f1.Sig.Name.Owner)
	}
	f2 := file.Items[2].(*ast.FuncDecl)
	if f2.GPU || f2.Shader == nil || f2.Shader.Stage != ast.ShaderCompute || f2.Shader.Workgroup[0] == nil || f2.Shader.Workgroup[2] == nil {
		t.Fatalf("item 2: unexpected compute shader %+v", f2.Shader)
	}
	f3 := file.Items[3].(*ast.FuncDecl)
	if !f3.Export || f3.Shader == nil || f3.Shader.Stage != ast.ShaderCompute || f3.Sig.TypeParams == nil {
		t.Fatalf("item 3: unexpected generic compute shader %+v", f3)
	}
	f4 := file.Items[4].(*ast.FuncDecl)
	if f4.Shader == nil || f4.Shader.Stage != ast.ShaderVertex {
		t.Fatalf("item 4: unexpected vertex shader %+v", f4.Shader)
	}
	f5 := file.Items[5].(*ast.FuncDecl)
	if !f5.Export || f5.Shader == nil || f5.Shader.Stage != ast.ShaderFragment {
		t.Fatalf("item 5: unexpected fragment shader %+v", f5.Shader)
	}
	for idx, wantName := range map[int]string{6: "gpu", 7: "shader"} {
		fn := file.Items[idx].(*ast.FuncDecl)
		if fn.GPU || fn.Shader != nil || in.Str(fn.Sig.Name.Name.Name) != wantName {
			t.Fatalf("item %d: expected plain func %q, got GPU=%v Shader=%v Name=%q", idx, wantName, fn.GPU, fn.Shader, in.Str(fn.Sig.Name.Name.Name))
		}
	}
	for idx, wantOwner := range map[int]string{8: "gpu", 9: "shader"} {
		fn := file.Items[idx].(*ast.FuncDecl)
		if fn.GPU || fn.Shader != nil || fn.Sig.Name.Owner == nil || in.Str(fn.Sig.Name.Owner.Name) != wantOwner {
			t.Fatalf("item %d: expected method on %q, got GPU=%v Shader=%v Owner=%v", idx, wantOwner, fn.GPU, fn.Shader, fn.Sig.Name.Owner)
		}
	}
}

func TestParseGPUAndShaderErrors(t *testing.T) {
	t.Parallel()
	cases := []struct {
		name string
		src  string
	}{
		{"compute missing dims", "shader compute Foo() {}\n"},
		{"compute two dims", "shader compute(64, 1) Foo() {}\n"},
		{"compute four dims", "shader compute(64, 1, 1, 1) Foo() {}\n"},
		{"naked gpu", "naked gpu Foo() {}\n"},
		{"gpu shader", "gpu shader vertex Foo() {}\n"},
		{"extern gpu", "extern gpu Foo()\n"},
		{"extern shader", "extern shader vertex Foo()\n"},
		{"extern gpu var", "extern gpu var X: u32\n"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			sm := source.NewSourceMap()
			f := sm.Add("bad.mk", []byte(tc.src))
			file, ds := ParseFile(f, source.NewInterner(), Options{})
			if len(ds) == 0 {
				t.Fatalf("expected syntax diagnostic for %q", tc.src)
			}
			if err := ast.Validate(file, tc.src); err != nil {
				t.Fatalf("ast.Validate failed on recovered tree: %v", err)
			}
		})
	}
}

func TestParseGPUVar(t *testing.T) {
	t.Parallel()
	src := `
gpu var Slots: [8]f32 = [0.0; 8]
export gpu var Counter: u32 = 0
var Host: u32 = 1
`
	sm := source.NewSourceMap()
	f := sm.Add("gpuvar.mk", []byte(src))
	in := source.NewInterner()
	file, ds := ParseFile(f, in, Options{})
	if len(ds) != 0 {
		t.Fatalf("unexpected diagnostics: %+v", ds)
	}
	if err := ast.Validate(file, src); err != nil {
		t.Fatalf("ast.Validate failed: %v", err)
	}
	if len(file.Items) != 3 {
		t.Fatalf("got %d items, want 3", len(file.Items))
	}
	g0 := file.Items[0].(*ast.GlobalDecl)
	if !g0.GPU || g0.Export || g0.Extern || in.Str(g0.Name.Name) != "Slots" {
		t.Fatalf("item 0: got GPU=%v Export=%v Extern=%v Name=%q", g0.GPU, g0.Export, g0.Extern, in.Str(g0.Name.Name))
	}
	g1 := file.Items[1].(*ast.GlobalDecl)
	if !g1.GPU || !g1.Export || g1.Extern || in.Str(g1.Name.Name) != "Counter" {
		t.Fatalf("item 1: got GPU=%v Export=%v Extern=%v Name=%q", g1.GPU, g1.Export, g1.Extern, in.Str(g1.Name.Name))
	}
	g2 := file.Items[2].(*ast.GlobalDecl)
	if g2.GPU || g2.Export || g2.Extern || in.Str(g2.Name.Name) != "Host" {
		t.Fatalf("item 2: got GPU=%v Export=%v Extern=%v Name=%q", g2.GPU, g2.Export, g2.Extern, in.Str(g2.Name.Name))
	}
}
