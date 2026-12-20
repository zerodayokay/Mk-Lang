// Why: recording a typed failure must not turn a checked read into an
// unknown allocation just because the runtime reads a pointer or a task id.
// What: effect contracts on fail and try paths on each hosted target.
// How: check the real runtime and compare against operations that do need
// storage, reach an unknown function or suspend.

package driver

import (
	"path/filepath"
	"strings"
	"testing"

	"mk/internal/types"
)

func TestTraceNoAlloc(t *testing.T) {
	dir := testPkg(t, map[string]string{"read.mk": `import std.binary

error Empty

noalloc Byte(src: []u8): Empty!u8 {
    if src.Len() == 0 {
        fail Empty
    }
    return src[0]
}

noalloc Read(src: []u8): Empty|binary.Bounds!u32 {
    _ = try Byte(src)
    return try binary.Big.U32(src, 1)
}
`})
	for _, target := range types.Targets() {
		t.Run(target.Name, func(t *testing.T) {
			s, err := NewSession(Config{Root: filepath.Join(dir, "read.mk"), Target: target})
			if err != nil {
				t.Fatal(err)
			}
			if r := s.Check(); ExitStatus(r.Report) != 0 {
				t.Fatal(diagLines(r))
			}
			a, err := s.QueryChecked("effects", []string{"Read"})
			if err != nil || a == nil || !a.Found {
				t.Fatalf("effects Read: %v %+v", err, a)
			}
			answerHas(t, a, "alloc absent", "panic possible")
		})
	}
}

func TestTraceEffectsStayConservative(t *testing.T) {
	for _, tc := range []struct{ name, code, witness string }{
		{"copy", `noalloc Copy(a: &Arena): OutOfMemory!str from a {
    return try a.Dup("word")
}`, "Arena.Dup"},
		{"callback", `noalloc Use(f: fn()) { f() }`, "indirect call at app/main.mk:1"},
		{"nested callback", `Run(f: fn()) {
    f()
}
noalloc Use(f: fn()) { Run(f) }`, "indirect call at app/main.mk:2"},
		{"scheduler", `nosuspend Pause(io: Io) { io.Yield() else {} }`, "Io.Yield"},
		{"other intrinsic", `import std.raw

noalloc Equal(a: *u8, b: *u8): bool {
    return raw.Same(a, b)
}`, "body unavailable"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := testPkg(t, map[string]string{
				"pkg.mk":      ffiManifest(nil),
				"app/main.mk": tc.code + "\n\nexport Main(sys: &System) { _ = sys }\n",
			})
			r := check(t, Config{Root: dir})
			if len(r.Report.Diags) != 1 || r.Report.Diags[0].Diag.Code.String() != "E0610" ||
				!strings.Contains(r.Report.Text(r.Sources), tc.witness) {
				t.Fatal(diagLines(r))
			}
		})
	}
}
