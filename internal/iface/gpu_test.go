package iface

import (
	"bytes"
	"reflect"
	"testing"

	"mk/internal/types"
)

func TestSignatureGPUAndShaderRoundTrip(t *testing.T) {
	a := withDecls(newGeo(false))
	plain := a.items.Get(a.id("geo.Add")).Decl.(*types.FuncDecl).Sig

	c64 := a.uintConst(64)
	c1 := a.uintConst(1)
	c32 := a.uintConst(32)

	cases := []struct {
		name string
		mod  func(s *types.Signature)
	}{
		{"gpu", func(s *types.Signature) { s.GPU = true }},
		{"vertex", func(s *types.Signature) { s.Shader = &types.ShaderInfo{Stage: types.ShaderVertex} }},
		{"fragment", func(s *types.Signature) { s.Shader = &types.ShaderInfo{Stage: types.ShaderFragment} }},
		{"compute_val", func(s *types.Signature) {
			s.Shader = &types.ShaderInfo{
				Stage: types.ShaderCompute,
				Workgroup: [3]types.ConstArg{
					{Kind: types.CAValue, Value: c64},
					{Kind: types.CAValue, Value: c1},
					{Kind: types.CAValue, Value: c1},
				},
			}
		}},
		{"compute_param", func(s *types.Signature) {
			s.Shader = &types.ShaderInfo{
				Stage: types.ShaderCompute,
				Workgroup: [3]types.ConstArg{
					{Kind: types.CAParam, Param: 0},
					{Kind: types.CAValue, Value: c32},
					{Kind: types.CAValue, Value: c1},
				},
			}
		}},
	}

	plainHash := a.h.Signature(&plain)
	seen := map[[32]byte]string{plainHash: "plain"}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			sig := plain
			tc.mod(&sig)
			write := func(w *walker) { w.writeSig(&sig, false) }
			var got types.Signature
			read := func(r *reader, d *Decoder) { got = r.readSig(d) }
			if _, err := storeTrip(a, a.env, write, read); err != nil {
				t.Fatal(err)
			}
			if !reflect.DeepEqual(got, sig) {
				t.Fatalf("same-session mismatch:\n got %+v\nwant %+v", got, sig)
			}
			b := withDecls(newGeo(true))
			enc, err := storeTrip(a, b.env, write, read)
			if err != nil {
				t.Fatal(err)
			}
			hA := a.h.Signature(&sig)
			hB := b.h.Signature(&got)
			if hA != hB {
				t.Fatalf("hash differs across sessions")
			}
			if prev, dup := seen[hA]; dup {
				t.Fatalf("hash collides with %s", prev)
			}
			seen[hA] = tc.name
			if re, err := storeTrip(b, b.env, func(w *walker) { w.writeSig(&got, false) }, read); err != nil || !bytes.Equal(re, enc) {
				t.Fatalf("re-encoding changed bytes (err=%v)", err)
			}
		})
	}
}

func TestGlobalDeclGPURoundTripAndHash(t *testing.T) {
	t.Parallel()
	a := withDecls(newGeo(false))
	sv := a.consts.Intern(types.ConstValue{Type: types.U32, Align: 4, Bytes: []byte{7, 0, 0, 0}})
	gpuDecl := &types.GlobalDecl{Type: types.U32, Value: sv, HasValue: true, GPU: true}
	cpuDecl := &types.GlobalDecl{Type: types.U32, Value: sv, HasValue: true, GPU: false}

	var got types.Decl
	if _, err := storeTrip(a, a.env, func(w *walker) { w.writeDecl(gpuDecl) }, func(r *reader, d *Decoder) { got = r.readDecl(d) }); err != nil {
		t.Fatal(err)
	}
	gd, ok := got.(*types.GlobalDecl)
	if !ok || !reflect.DeepEqual(gd, gpuDecl) || !gd.GPU {
		t.Fatalf("round-trip GlobalDecl mismatch: got %+v want %+v", got, gpuDecl)
	}

	hGPU := a.h.Decl(&types.Item{Kind: types.KindGlobal, Exported: true, Decl: gpuDecl})
	hCPU := a.h.Decl(&types.Item{Kind: types.KindGlobal, Exported: true, Decl: cpuDecl})
	if hGPU == hCPU {
		t.Fatal("Hasher.Decl did not distinguish GPU=true from GPU=false on GlobalDecl")
	}
}
