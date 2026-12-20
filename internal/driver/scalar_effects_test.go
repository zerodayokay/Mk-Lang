// Why: value geometry needs both precisions without a scheduler or allocator.
// What: the effect proof for float encodings, lengths and camera angles.
// How: check a caller on every target and read the two facts independently.

package driver

import (
	"path/filepath"
	"testing"

	"mk/internal/types"
)

func TestScalarGeometryEffects(t *testing.T) {
	dir := testPkg(t, map[string]string{"coords.mk": `import std.math

nosuspend noalloc Direction(x: f64, y: f32): f64 {
    a := f64.FromBits(x.Bits())
    b := f32.FromBits(y.Bits())
    n := math.Hypot(a, f64(b))
    return math.Tan(n) + f64(math.SqrtF32(b)) + f64(math.CosF32(b))
}
`})
	for _, target := range types.Targets() {
		t.Run(target.Name, func(t *testing.T) {
			s, err := NewSession(Config{Root: filepath.Join(dir, "coords.mk"), Target: target})
			if err != nil {
				t.Fatal(err)
			}
			r := s.Check()
			if ExitStatus(r.Report) != 0 {
				t.Fatal(diagLines(r))
			}
			a, err := s.QueryChecked("effects", []string{"Direction"})
			if err != nil || a == nil || !a.Found {
				t.Fatalf("effects Direction: %v %+v", err, a)
			}
			answerHas(t, a, "alloc absent", "suspend absent")
		})
	}
}
