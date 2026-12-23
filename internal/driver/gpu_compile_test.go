// Why: native Mk GPU shader compilation plugs into the driver's cache
// (KindGPU), whole-build fastbuild, walkcache (checkWalkShaders), --emit-gpu
// artifact dumps, --backend=native fallback, and post-mono validation; every
// integration seam must stay deterministic, sound, and self-repairing under
// MK_CACHE_VERIFY=1.
//
// What: end-to-end driver integration tests covering:
//  1. KindGPU warm hits, determinism, MK_CACHE_VERIFY=1 poisoned-entry repair,
//     --emit-gpu cold/warm dumps + stale-file cleanup + duplicate short names.
//  2. walkcache invalidation when an own-package `gpu` helper body changes to
//     introduce E1305 (both regular check and MK_CACHE_VERIFY=1).
//  3. Post-mono generic GPU validation (E1302/E1303/E1301/E0705) and
//     --backend=native fallback on programs calling ShaderOf/BytesOf/etc.

package driver

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"mk/internal/cache"
	"mk/internal/diag"
)

func TestDriverGPUCacheVerifyAndEmit(t *testing.T) {
	tools := needTools(t)
	dir := writeTree(t, map[string]string{
		"pkg.mk": manifest(map[string]string{"bins": `[pkg.Bin(name: "gpucache", root: "app", link_script: "", cpu: "", subsystem: "console")]`}),
		"a/a.mk": `import std.gpu

export shader compute(64, 1, 1) Kernel(gid: gpu.GlobalId, dst: gpu.StorageMut[0, 0, u32]) {
	dst[gid.xyz.x] = gid.xyz.x + 1
}
`,
		"b/b.mk": `import std.gpu

export shader compute(64, 1, 1) Kernel(gid: gpu.GlobalId, dst: gpu.StorageMut[0, 0, u32]) {
	dst[gid.xyz.x] = gid.xyz.x + 2
}
`,
		"app/app.mk": `import std.gpu
import a
import b

export Main(sys: &System): int {
	_ = sys
	s1 := gpu.ShaderOf(a.Kernel)
	s2 := gpu.ShaderOf(b.Kernel)
	if s1.code.spirv.Len() == 0 || s2.code.spirv.Len() == 0 {
		Panic("empty spirv")
	}
	return 0
}
`,
	})

	cacheDir := filepath.Join(t.TempDir(), "cache")
	emitDir := filepath.Join(t.TempDir(), "emit")
	outPath := filepath.Join(t.TempDir(), "gpucache"+exeSuffix(HostTarget()))

	// An unrelated shader may share the dump directory.
	stalePath := filepath.Join(emitDir, "gpucache", "stale.spv")
	if err := os.MkdirAll(filepath.Dir(stalePath), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(stalePath, []byte("stale"), 0o644); err != nil {
		t.Fatal(err)
	}

	build := func(c Config, out string) (Result, []byte) {
		t.Helper()
		s, err := NewSession(c)
		if err != nil {
			t.Fatal(err)
		}
		res, paths, err := s.Build(out)
		if err != nil {
			t.Fatal(err)
		}
		if len(res.Report.Diags) > 0 || len(paths) != 1 {
			t.Fatalf("build failed: paths=%d diags=%s", len(paths), res.Report.Text(res.Sources))
		}
		b, err := os.ReadFile(paths[0])
		if err != nil {
			t.Fatal(err)
		}
		return res, b
	}

	// 1. Cold build with --emit-gpu populates KindGPU and dumps distinct files for a.Kernel & b.Kernel.
	cfg := Config{Root: dir, Target: HostTarget(), Tools: tools, CacheDir: cacheDir, EmitGPUDir: emitDir}
	_, coldExe := build(cfg, outPath)
	if data, err := os.ReadFile(stalePath); err != nil || string(data) != "stale" {
		t.Fatalf("--emit-gpu changed an unrelated file")
	}
	ents, err := os.ReadDir(filepath.Join(emitDir, "gpucache"))
	if err != nil {
		t.Fatal(err)
	}
	spvCount := 0
	for _, e := range ents {
		if strings.HasSuffix(e.Name(), ".spv") && e.Name() != filepath.Base(stalePath) {
			spvCount++
		}
	}
	if spvCount != 2 {
		t.Fatalf("expected 2 distinct .spv files for a.Kernel and b.Kernel, got %d", spvCount)
	}

	// 2. Warm rebuild without --emit-gpu produces byte-identical binary.
	cfgWarm := Config{Root: dir, Target: HostTarget(), Tools: tools, CacheDir: cacheDir}
	_, warmExe := build(cfgWarm, outPath)
	if !bytes.Equal(coldExe, warmExe) {
		t.Fatal("warm GPU build bytes differ from cold build")
	}

	// 3. Poison a KindGPU entry and verify MK_CACHE_VERIFY=1 detects AND repairs it.
	gpuDir := filepath.Join(cacheDir, "v1", string(cache.KindGPU))
	var gpuFiles []string
	_ = filepath.WalkDir(gpuDir, func(p string, d os.DirEntry, err error) error {
		if err == nil && !d.IsDir() {
			gpuFiles = append(gpuFiles, p)
		}
		return nil
	})
	if len(gpuFiles) == 0 {
		t.Fatal("expected KindGPU entries in cache store")
	}
	// Overwrite first KindGPU entry with a valid-framed but wrong SPIR-V payload.
	st, err := cache.Open(cacheDir, cache.Options{})
	if err != nil {
		t.Fatal(err)
	}
	keyHex := filepath.Base(gpuFiles[0])
	// Re-poison via st.RemoveFile + st.Put with a bogus SPIR-V payload.
	if err := os.Remove(gpuFiles[0]); err != nil {
		t.Fatal(err)
	}
	// Parse hex hash from filename.
	if len(keyHex) >= 64 {
		var kh [32]byte
		for i := 0; i < 32; i++ {
			var b byte
			for j := 0; j < 2; j++ {
				c := keyHex[i*2+j]
				var nib byte
				switch {
				case c >= '0' && c <= '9':
					nib = c - '0'
				case c >= 'a' && c <= 'f':
					nib = c - 'a' + 10
				}
				b = (b << 4) | nib
			}
			kh[i] = b
		}
		bogus := encodeGPUCachePayload([]byte{0x03, 0x02, 0x23, 0x07, 0, 0, 0, 0}, nil)
		if err := st.Put(cache.KindGPU, kh, bogus); err != nil {
			t.Fatal(err)
		}
		// Run 1 with CacheVerify: must report E0000 mismatch AND repair the entry.
		cfgVerify := Config{Root: dir, Target: HostTarget(), Tools: tools, CacheDir: cacheDir, CacheVerify: true}
		s1, err := NewSession(cfgVerify)
		if err != nil {
			t.Fatal(err)
		}
		r1, _, err := s1.Build(outPath)
		if err != nil {
			t.Fatal(err)
		}
		foundICE := false
		for _, d := range r1.Report.Diags {
			if d.Diag.Code == diag.E0000 && strings.Contains(d.Diag.Message, "KindGPU") {
				foundICE = true
			}
		}
		if !foundICE {
			t.Fatalf("expected E0000 KindGPU mismatch on poisoned entry, got: %s", r1.Report.Text(r1.Sources))
		}
		// Run 2 with CacheVerify: entry must now be repaired and pass cleanly!
		_, repairedExe := build(cfgVerify, outPath)
		if !bytes.Equal(repairedExe, coldExe) {
			t.Fatal("repaired GPU build bytes differ from original")
		}
	}
}

func TestDriverGPUWalkCacheInvalidatesHelperEdit(t *testing.T) {
	dir := writeTree(t, map[string]string{
		"pkg.mk": manifest(map[string]string{"bins": `[pkg.Bin(name: "gpuwalk", root: "app", link_script: "", cpu: "", subsystem: "console")]`}),
		"helper/helper.mk": `import std.gpu

export gpu SyncStep(ctx: gpu.ComputeCtx, lid: u32) {
	_ = lid
	ctx.WorkgroupBarrier()
}
`,
		"app/app.mk": `import std.gpu
import helper

shader compute(64, 1, 1) K(ctx: gpu.ComputeCtx, lid: gpu.LocalIndex) {
	helper.SyncStep(ctx, lid.value)
}

export Main(sys: &System): int {
	_ = sys
	_ = gpu.ShaderOf(K)
	return 0
}
`,
	})

	cacheDir := filepath.Join(t.TempDir(), "cache")
	checkOnce := func(verify bool) Result {
		t.Helper()
		s, err := NewSession(Config{Root: dir, Target: HostTarget(), CacheDir: cacheDir, CacheVerify: verify})
		if err != nil {
			t.Fatal(err)
		}
		return s.Check()
	}

	// 1. Clean check populates walk markers for main and helper.
	r1 := checkOnce(false)
	if len(r1.Report.Diags) != 0 {
		t.Fatalf("initial check failed: %s", r1.Report.Text(r1.Sources))
	}

	// 2. Edit helper.SyncStep's body (same signature!) to introduce a divergent barrier (E1305).
	badHelper := `import std.gpu

export gpu SyncStep(ctx: gpu.ComputeCtx, lid: u32) {
	if lid == 0 {
		ctx.WorkgroupBarrier()
	}
}
`
	if err := os.WriteFile(filepath.Join(dir, "helper", "helper.mk"), []byte(badHelper), 0o644); err != nil {
		t.Fatal(err)
	}

	// 3. Warm check MUST invalidate main's walk marker and report E1305!
	r2 := checkOnce(false)
	hasE1305 := false
	for _, d := range r2.Report.Diags {
		if d.Diag.Code == diag.E1305 {
			hasE1305 = true
		}
	}
	if !hasE1305 {
		t.Fatalf("expected E1305 after cross-module gpu helper body edit, got: %s", r2.Report.Text(r2.Sources))
	}

	// 4. MK_CACHE_VERIFY=1 must agree (zero E0000 ICE).
	r3 := checkOnce(true)
	for _, d := range r3.Report.Diags {
		if d.Diag.Code == diag.E0000 {
			t.Fatalf("walkcache verify ICE after gpu helper edit: %s", r3.Report.Text(r3.Sources))
		}
	}
}

func TestDriverGPUPostMonoChecksAndNativeBackend(t *testing.T) {
	t.Run("post_mono_rejects_bad_generic_and_host_intrinsics", func(t *testing.T) {
		cases := []struct {
			name string
			src  string
			want diag.Code
		}{
			{
				name: "wrong_texture_load",
				src: `import std.gpu
shader compute(1, 1, 1) BadTexture(tex: gpu.Texture2D[0, 0, u32], dst: gpu.StorageMut[0, 1, gpu.Vec4f]) {
    dst[0] = tex.Load(gpu.V2i(0, 0), 0)
}
export Main(sys: &System) {
    _ = sys
    _ = gpu.ShaderOf(BadTexture)
}
`,
				want: diag.E1302,
			},
			{
				name: "wrong_texture_store",
				src: `import std.gpu
shader compute(1, 1, 1) BadTexture(tex: gpu.StorageTex2DMut[0, 0, gpu.FmtRgba8Sint]) {
    tex.Store(gpu.V2i(0, 0), gpu.V4(0.0, 0.0, 0.0, 0.0))
}
export Main(sys: &System) {
    _ = sys
    _ = gpu.ShaderOf(BadTexture)
}
`,
				want: diag.E1302,
			},
			{
				name: "wrong_texture_component",
				src: `import std.gpu
shader compute(1, 1, 1) BadTexture(tex: gpu.Texture3D[0, 0, bool]) {
    _ = tex
}
export Main(sys: &System) {
    _ = sys
    _ = gpu.ShaderOf(BadTexture)
}
`,
				want: diag.E1302,
			},
			{
				name: "generic_padded_type_in_bytesof",
				src: `import std.gpu
struct Padded {
	a: u8
	b: u32
}
Corrupt[T: Plain](x: &T): []u8 from x { return gpu.BytesOf(x) }
export Main(sys: &System) {
	_ = sys
	var p := Padded(a: 1, b: 2)
	_ = Corrupt(&p)
}
`,
				want: diag.E1302,
			},
			{
				name: "generic_workgroup_limit_exceeded",
				src: `import std.gpu
shader compute(W, 1, 1) BadWg[const W: int](gid: gpu.GlobalId) { _ = gid }
export Main(sys: &System) {
	_ = sys
	_ = gpu.ShaderOf(BadWg[4096])
}
`,
				want: diag.E1303,
			},
			{
				name: "generic_slot_out_of_range",
				src: `import std.gpu
shader compute(64, 1, 1) BadSlot[const B: int](s: gpu.Storage[0, B, u32]) { _ = s }
export Main(sys: &System) {
	_ = sys
	_ = gpu.ShaderOf(BadSlot[99])
}
`,
				want: diag.E1303,
			},
			{
				name: "storage_indexed_field_mutation_rejected",
				src: `import std.gpu
shader compute(64, 1, 1) BadFieldWrite(gid: gpu.GlobalId, rw: gpu.StorageMut[0, 0, gpu.Vec4f]) {
	rw[gid.xyz.x].x = 1.0
}
export Main(sys: &System) {
	_ = sys
	_ = gpu.ShaderOf(BadFieldWrite)
}
`,
				want: diag.E1301,
			},
			{
				name: "opt_must_in_gpu_rejected",
				src: `import std.gpu
shader compute(64, 1, 1) BadMust(gid: gpu.GlobalId, dst: gpu.StorageMut[0, 0, f32]) {
	v: ?f32 = none
	dst[gid.xyz.x] = v.Must()
}
export Main(sys: &System) {
	_ = sys
	_ = gpu.ShaderOf(BadMust)
}
`,
				want: diag.E1301,
			},
			{
				name: "shaderof_as_fn_value_rejected",
				src: `import std.gpu
export Main(sys: &System) {
	_ = sys
	_ = gpu.BytesOf[u32]
}
`,
				want: diag.E0705,
			},
		}
		for _, tc := range cases {
			tc := tc
			t.Run(tc.name, func(t *testing.T) {
				dir := writeTree(t, map[string]string{
					"pkg.mk":     manifest(map[string]string{"bins": `[pkg.Bin(name: "badgpu", root: "app", link_script: "", cpu: "", subsystem: "console")]`}),
					"app/app.mk": tc.src,
				})
				s, err := NewSession(Config{Root: dir, Target: HostTarget(), NoCache: true})
				if err != nil {
					t.Fatal(err)
				}
				res := s.Check()
				found := false
				for _, d := range res.Report.Diags {
					if d.Diag.Code == tc.want {
						found = true
					}
				}
				if !found {
					t.Fatalf("expected %s, got: %s", tc.want, res.Report.Text(res.Sources))
				}
			})
		}
	})

	t.Run("native_backend_fallback_with_gpu_intrinsics", func(t *testing.T) {
		tools := needTools(t)
		dir := writeTree(t, map[string]string{
			"pkg.mk": manifest(map[string]string{"bins": `[pkg.Bin(name: "gpunat", root: "app", link_script: "", cpu: "", subsystem: "console")]`}),
			"app/app.mk": `import std.gpu

struct Vtx {
	pos: gpu.Attr[0, gpu.Vec2f]
	col: gpu.Attr[1, gpu.Unorm8x2]
	pad: [2]u8
}

shader compute(64, 1, 1) K(gid: gpu.GlobalId, dst: gpu.StorageMut[0, 0, u32]) {
	dst[gid.xyz.x] = gid.xyz.x
}

export Main(sys: &System): int {
	_ = sys
	sh := gpu.ShaderOf(K)
	var x: u32 = 42
	var xs: [2]u32 = [1, 2]
	_ = gpu.BytesOf(&x)
	_ = gpu.SliceBytes(&xs)
	_ = gpu.SliceBytesMut(mut xs)
	vl := gpu.VertexLayoutOf[Vtx](gpu.StepMode.Vertex)
	if sh.code.spirv.Len() == 0 || vl.attributes.Len() != 2 {
		Panic("bad gpu intrinsics")
	}
	return 0
}
`,
		})
		outPath := filepath.Join(t.TempDir(), "gpunat"+exeSuffix(HostTarget()))
		s, err := NewSession(Config{Root: dir, Target: HostTarget(), Tools: tools, Backend: BackendNative, NoCache: true})
		if err != nil {
			t.Fatal(err)
		}
		res, paths, err := s.Build(outPath)
		if err != nil {
			t.Fatal(err)
		}
		if len(res.Report.Diags) > 0 || len(paths) != 1 {
			t.Fatalf("--backend=native GPU fallback failed: %s", res.Report.Text(res.Sources))
		}
	})
}

func TestGPUDumpOwnership(t *testing.T) {
	dir := t.TempDir()
	base := sanitizeShaderFile("mk.main.Check")
	current := base + ".hlsl"
	edited := base + ".gpuir"
	stale := base + ".dxil"
	old := gpuDump{current: []byte("old"), edited: []byte("old"), stale: []byte("old")}
	if err := publishGPUDumps(dir, []gpuDump{old}); err != nil {
		t.Fatal(err)
	}
	write := func(name string) {
		t.Helper()
		if err := os.WriteFile(filepath.Join(dir, name), []byte("handmade"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	check := func(name, want string) {
		t.Helper()
		data, err := os.ReadFile(filepath.Join(dir, name))
		if err != nil || string(data) != want {
			t.Fatalf("%s = %q, %v, want %q", name, data, err, want)
		}
	}
	write(edited)
	if err := publishGPUDumps(dir, []gpuDump{old}); err == nil {
		t.Fatal("overwrote a hand-edited artifact")
	}
	check(edited, "handmade")
	check(stale, "old")
	next := gpuDump{current: []byte("new")}
	if err := publishGPUDumps(dir, []gpuDump{next}); err != nil {
		t.Fatal(err)
	}
	check(edited, "handmade")
	check(current, "new")
	if _, err := os.Stat(filepath.Join(dir, stale)); !os.IsNotExist(err) {
		t.Fatalf("stale dump survived: %v", err)
	}
	write(stale)
	if err := publishGPUDumps(dir, []gpuDump{old}); err == nil {
		t.Fatal("accepted unowned files")
	}
	check(stale, "handmade")
	check(current, "new")
}

func TestDriverGPUNumWorkgroups(t *testing.T) {
	tools := needTools(t)
	dir := writeTree(t, map[string]string{
		"pkg.mk": manifest(map[string]string{"bins": `[pkg.Bin(name: "groups", root: "app", link_script: "", cpu: "", subsystem: "console")]`}),
		"app/app.mk": `import std.gpu
shader compute(64, 1, 1) Groups(gid: gpu.GlobalId, count: gpu.NumWorkgroups, dst: gpu.StorageMut[0, 0, u32]) {
    dst[gid.X()] = count.xyz.x
}
export Main(sys: &System) {
    _ = sys
    _ = gpu.ShaderOf(Groups)
}
`,
	})
	cfg := Config{Root: dir, Target: HostTarget(), Tools: tools, CacheDir: t.TempDir(), EmitGPUDir: t.TempDir()}
	build := func() Result {
		t.Helper()
		session, err := NewSession(cfg)
		if err != nil {
			t.Fatal(err)
		}
		res, _, err := session.Build(filepath.Join(t.TempDir(), "groups"+exeSuffix(HostTarget())))
		if err != nil {
			t.Fatal(err)
		}
		return res
	}
	res := build()
	if len(res.Report.Diags) != 0 {
		t.Fatal(res.Report.Text(res.Sources))
	}
	for _, ext := range []string{"spv", "hlsl"} {
		files, err := filepath.Glob(filepath.Join(cfg.EmitGPUDir, "groups", "*."+ext))
		if err != nil || len(files) != 1 {
			t.Fatalf("*.%s = %v, %v, want one file", ext, files, err)
		}
		if ext == "hlsl" {
			data, err := os.ReadFile(files[0])
			if err != nil || !bytes.Contains(data, []byte("_mk_num_workgroups")) {
				t.Fatalf("missing HLSL group count, %v", err)
			}
		}
	}
}

func TestDriverGPUWhenAndPrivate(t *testing.T) {
	t.Run("cross_module_gpu_var_export_and_cache_invalidation", func(t *testing.T) {
		tools := needTools(t)
		mkTree := func(initVal string) map[string]string {
			return map[string]string{
				"pkg.mk": manifest(map[string]string{"bins": `[pkg.Bin(name: "gpup", root: "app", link_script: "", cpu: "", subsystem: "console")]`}),
				"state/state.mk": `export gpu var SharedSeed: u32 = ` + initVal + `

export gpu BumpSeed(add: u32): u32 {
	SharedSeed += add
	return SharedSeed
}
`,
				"app/app.mk": `import std.gpu
import state

shader compute(64, 1, 1) UseCross(gid: gpu.GlobalId, dst: gpu.StorageMut[0, 0, u32]) {
	dst[gid.xyz.x] = state.BumpSeed(gid.xyz.x)
}

export Main(sys: &System): int {
	_ = sys
	sh := gpu.ShaderOf(UseCross)
	if sh.code.spirv.Len() == 0 {
		Panic("empty spirv")
	}
	return 0
}
`,
			}
		}
		dir := writeTree(t, mkTree("7"))
		cacheDir := filepath.Join(t.TempDir(), "cache")
		emit1 := filepath.Join(t.TempDir(), "emit1")
		emit2 := filepath.Join(t.TempDir(), "emit2")
		out1 := filepath.Join(t.TempDir(), "gpup1"+exeSuffix(HostTarget()))
		out2 := filepath.Join(t.TempDir(), "gpup2"+exeSuffix(HostTarget()))

		runBuild := func(emitDir, out string) []byte {
			t.Helper()
			s, err := NewSession(Config{Root: dir, Target: HostTarget(), Tools: tools, CacheDir: cacheDir, EmitGPUDir: emitDir})
			if err != nil {
				t.Fatal(err)
			}
			res, paths, err := s.Build(out)
			if err != nil {
				t.Fatal(err)
			}
			if len(res.Report.Diags) > 0 || len(paths) != 1 {
				t.Fatalf("build failed: %s", res.Report.Text(res.Sources))
			}
			ents, err := os.ReadDir(filepath.Join(emitDir, "gpup"))
			if err != nil {
				t.Fatal(err)
			}
			for _, e := range ents {
				if strings.HasSuffix(e.Name(), ".spv") {
					b, err := os.ReadFile(filepath.Join(emitDir, "gpup", e.Name()))
					if err != nil {
						t.Fatal(err)
					}
					return b
				}
			}
			t.Fatalf("no .spv dumped in %s", emitDir)
			return nil
		}

		spv1 := runBuild(emit1, out1)
		// Edit the exported gpu var initializer in module `state`; cache must invalidate and emit new SPIR-V.
		if err := os.WriteFile(filepath.Join(dir, "state/state.mk"), []byte(mkTree("42")["state/state.mk"]), 0o644); err != nil {
			t.Fatal(err)
		}
		spv2 := runBuild(emit2, out2)
		if bytes.Equal(spv1, spv2) {
			t.Fatalf("editing exported gpu var initializer did not invalidate cached SPIR-V")
		}
	})

	t.Run("cpu_transitive_gpu_var_rejected_E1301", func(t *testing.T) {
		cases := []struct {
			name    string
			src     string
			wantSub string
		}{
			{
				name:    "direct_helper",
				wantSub: "gpu var",
				src: `gpu var Scratch: u32 = 1

gpu ReadScratch(): u32 {
	return Scratch
}

export Main(sys: &System): int {
	_ = sys
	_ = ReadScratch()
	return 0
}
`,
			},
			{
				name:    "two_hop_helper",
				wantSub: "gpu var",
				src: `gpu var Scratch: [4]f32 = [0.0; 4]

gpu Leaf(i: u32): f32 {
	return Scratch[Cast[int](i & 3)]
}

gpu Mid(i: u32): f32 {
	return Leaf(i)
}

export Main(sys: &System): int {
	_ = sys
	_ = Mid(0)
	return 0
}
`,
			},
			{
				name:    "live_disabled_when_in_shader",
				wantSub: "When[false",
				src: `import std.gpu

shader compute(1, 1, 1) BadWhen(dst: gpu.StorageMut[0, 0, f32]) {
	w := gpu.When[false, f32].None()
	dst[0] = w.Get()
}

export Main(sys: &System): int {
	_ = sys
	_ = gpu.ShaderOf(BadWhen)
	return 0
}
`,
			},
		}
		for _, tc := range cases {
			tc := tc
			t.Run(tc.name, func(t *testing.T) {
				dir := writeTree(t, map[string]string{
					"pkg.mk":     manifest(map[string]string{"bins": `[pkg.Bin(name: "badpriv", root: "app", link_script: "", cpu: "", subsystem: "console")]`}),
					"app/app.mk": tc.src,
				})
				s, err := NewSession(Config{Root: dir, Target: HostTarget(), NoCache: true})
				if err != nil {
					t.Fatal(err)
				}
				res := s.Check()
				found := false
				for _, d := range res.Report.Diags {
					if d.Diag.Code == diag.E1301 && strings.Contains(d.Diag.Message, tc.wantSub) {
						found = true
					}
				}
				if !found {
					t.Fatalf("%s: expected E1301 containing %q, got: %s", tc.name, tc.wantSub, res.Report.Text(res.Sources))
				}
			})
		}
	})

	t.Run("adversarial_compiler_fixes", func(t *testing.T) {
		tools := needTools(t)

		// #1: --backend=native on multi-module package with gpu var helper in separate module (no ICE).
		t.Run("native_backend_multi_module_gpu_var", func(t *testing.T) {
			dir := writeTree(t, map[string]string{
				"pkg.mk": manifest(map[string]string{"bins": `[pkg.Bin(name: "natpriv", root: "app", link_script: "", cpu: "", subsystem: "console")]`}),
				"state/state.mk": `export gpu var G: u32 = 7

export gpu ReadG(): u32 {
	return G
}
`,
				"app/app.mk": `import std.gpu
import state

shader compute(1, 1, 1) UseG(dst: gpu.StorageMut[0, 0, u32]) {
	dst[0] = state.ReadG()
}

export Main(sys: &System): int {
	_ = sys
	sh := gpu.ShaderOf(UseG)
	if sh.code.spirv.Len() == 0 {
		Panic("empty")
	}
	return 0
}
`,
			})
			outPath := filepath.Join(t.TempDir(), "natpriv"+exeSuffix(HostTarget()))
			s, err := NewSession(Config{Root: dir, Target: HostTarget(), Tools: tools, Backend: BackendNative, NoCache: true})
			if err != nil {
				t.Fatal(err)
			}
			res, paths, err := s.Build(outPath)
			if err != nil {
				t.Fatal(err)
			}
			if len(res.Report.Diags) > 0 || len(paths) != 1 {
				t.Fatalf("--backend=native multi-module gpu var failed: %s", res.Report.Text(res.Sources))
			}
		})

		// #2: CPU E1301 guard catches const and var fn-values pointing to gpu-var helpers.
		for _, tc := range []struct {
			name string
			src  string
		}{
			{
				name: "const_fn_val_bypass",
				src: `gpu var G: u32 = 42

gpu ReadG(): u32 {
	return G
}

const CB: fn(): u32 = ReadG

export Main(sys: &System): int {
	_ = sys
	return int(CB())
}
`,
			},
			{
				name: "var_fn_val_bypass",
				src: `gpu var G: u32 = 42

gpu ReadG(): u32 {
	return G
}

var VCB: fn(): u32 = ReadG

export Main(sys: &System): int {
	_ = sys
	return int(VCB())
}
`,
			},
		} {
			tc := tc
			t.Run(tc.name, func(t *testing.T) {
				dir := writeTree(t, map[string]string{
					"pkg.mk":     manifest(map[string]string{"bins": `[pkg.Bin(name: "fnval", root: "app", link_script: "", cpu: "", subsystem: "console")]`}),
					"app/app.mk": tc.src,
				})
				s, err := NewSession(Config{Root: dir, Target: HostTarget(), NoCache: true})
				if err != nil {
					t.Fatal(err)
				}
				res := s.Check()
				found := false
				for _, d := range res.Report.Diags {
					if d.Diag.Code == diag.E1301 && strings.Contains(d.Diag.Message, "gpu var") {
						found = true
					}
				}
				if !found {
					t.Fatalf("%s: expected E1301 for fn-value bypass, got: %s", tc.name, res.Report.Text(res.Sources))
				}
			})
		}

		// #3, #5, #6, #7, #10: End-to-end build (check + borrow + mono + gpuir + SPIR-V + HLSL + DXC + codegen):
		// generic gpu helpers with gpu var & gpu.When, zero-sized When[false] in array/?/enum,
		// local When[true, RayQuery], nested When in Immediate/Vertex/Varying, and `runtime && Enabled` pruning.
		t.Run("generic_helpers_and_edge_when_build_end_to_end", func(t *testing.T) {
			dir := writeTree(t, map[string]string{
				"pkg.mk": manifest(map[string]string{"bins": `[pkg.Bin(name: "edgegpu", root: "app", link_script: "", cpu: "", subsystem: "console")]`}),
				"app/app.mk": `import std.gpu

gpu var G: u32 = 5

gpu ReadGen[const Add: u32](): u32 {
	return G + Add
}

gpu ReadWhen[const E: bool](w: gpu.When[E, gpu.Storage[0, 1, f32]]): f32 {
	if E {
		return w.Get()[0]
	}
	return 0.0
}

struct ZeroArrRec {
	a: u32
	z: [4]gpu.When[false, f32]
}

enum MixedEnum {
	A(v: u32)
	B(w: gpu.When[false, f32])
}

struct ImmNested {
	x: f32
	y: gpu.When[true, gpu.When[true, f32]]
	z: gpu.When[true, gpu.When[false, f32]]
}

struct VertNested {
	pos: gpu.Attr[0, gpu.Vec3f]
	nrm: gpu.When[true, gpu.When[true, gpu.Attr[1, gpu.Vec3f]]]
	skip: gpu.When[true, gpu.When[false, gpu.Attr[2, gpu.Vec2f]]]
}

struct VaryNested {
	uv: gpu.Vec2f
	opt_on: gpu.When[true, gpu.When[true, gpu.Vec4f]]
	opt_off: gpu.When[true, gpu.When[false, gpu.Vec4f]]
}

shader compute(64, 1, 1) EdgeCs[const E: bool](
	gid: gpu.GlobalId,
	dst: gpu.StorageMut[0, 0, ZeroArrRec],
	opt: gpu.When[E, gpu.Storage[0, 1, f32]],
	imm: gpu.Immediate[ImmNested],
) {
	var tag: u32 = ReadGen[3]() + Cast[u32](ReadWhen[E](opt) + imm.Get().y.Get().Get())
	var o: ?gpu.When[false, f32] = some(gpu.When[false, f32].None())
	match o {
		some(_) { tag += 1 }
		none {}
	}
	var e := MixedEnum.B(w: gpu.When[false, f32].None())
	match e {
		MixedEnum.A(v) { tag += v }
		MixedEnum.B(..) { tag += 2 }
	}
	if gid.X() == 0 && E {
		b := opt.Get()
		tag += Cast[u32](b[0])
	}
	var rq: gpu.RayQuery = Zero[gpu.RayQuery]()
	wrq := gpu.When[true, gpu.RayQuery].Some(rq)
	var q := wrq.Get()
	if q.Proceed() {
		tag += 1
	}
	dst[gid.X()] = ZeroArrRec(a: tag, z: [gpu.When[false, f32].None(); 4])
}

shader vertex VsNest(v: gpu.Vertex[0, VertNested]): gpu.VertexOut[VaryNested] {
	return gpu.VertexOut[VaryNested](
		pos: gpu.V4(v.val.pos.val.x, v.val.pos.val.y, v.val.pos.val.z, 1.0),
		out: VaryNested(
			uv: gpu.V2(0.0, 0.0),
			opt_on: gpu.When[true, gpu.When[true, gpu.Vec4f]].Some(gpu.When[true, gpu.Vec4f].Some(gpu.V4(1.0, 0.0, 0.0, 1.0))),
			opt_off: gpu.When[true, gpu.When[false, gpu.Vec4f]].Some(gpu.When[false, gpu.Vec4f].None()),
		),
	)
}

shader fragment FsNest(v: VaryNested): gpu.Vec4f {
	return v.opt_on.Get().Get()
}

export Main(sys: &System): int {
	_ = sys
	s0 := gpu.ShaderOf(EdgeCs[false])
	s1 := gpu.ShaderOf(EdgeCs[true])
	vs := gpu.ShaderOf(VsNest)
	fs := gpu.ShaderOf(FsNest)
	vl := gpu.VertexLayoutOf[VertNested](gpu.StepMode.Vertex)
	if s0.bindings.Len() != 1 || s1.bindings.Len() != 2 || vs.code.spirv.Len() == 0 || fs.code.spirv.Len() == 0 || vl.attributes.Len() != 2 {
		Panic("bad edge shaders")
	}
	return 0
}
`,
			})
			outPath := filepath.Join(t.TempDir(), "edgegpu"+exeSuffix(HostTarget()))
			s, err := NewSession(Config{Root: dir, Target: HostTarget(), Tools: tools, NoCache: true})
			if err != nil {
				t.Fatal(err)
			}
			res, paths, err := s.Build(outPath)
			if err != nil {
				t.Fatal(err)
			}
			if len(res.Report.Diags) > 0 || len(paths) != 1 {
				t.Fatalf("end-to-end edge build failed: %s", res.Report.Text(res.Sources))
			}
		})
	})
}
