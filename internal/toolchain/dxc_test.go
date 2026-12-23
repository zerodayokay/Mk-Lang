// Why: DXC discovery and hermetic DXIL compilation must locate Windows SDK
// dxc.exe + dxil.dll cleanly and produce identical signed DXBC containers
// across separate scratch directories.
//
// What: TestDiscoverDXCAndDeterminism.

package toolchain

import (
	"bytes"
	"context"
	"testing"
)

func TestDiscoverDXCAndDeterminism(t *testing.T) {
	t.Parallel()
	dxc, err := DiscoverDXC("")
	if err != nil {
		t.Skipf("dxc not present: %v", err)
	}
	if dxc.Identity.IsZero() {
		t.Fatalf("expected non-zero DXC identity hash for %s", dxc.Path)
	}
	src := `
RWStructuredBuffer<float> dst : register(u0, space0);
[numthreads(64, 1, 1)]
void main(uint3 tid : SV_DispatchThreadID) {
    uint n, s;
    dst.GetDimensions(n, s);
    if (tid.x < n) {
        dst[tid.x] = dst[tid.x] * 2.0f;
    }
}
`
	b1, err := CompileDXIL(context.Background(), dxc, src, "main", "cs_6_0", nil)
	if err != nil {
		t.Fatalf("CompileDXIL #1 failed: %v", err)
	}
	b2, err := CompileDXIL(context.Background(), dxc, src, "main", "cs_6_0", nil)
	if err != nil {
		t.Fatalf("CompileDXIL #2 failed: %v", err)
	}
	if !bytes.Equal(b1, b2) {
		t.Fatalf("DXIL output differed between two independent scratch directories (%d vs %d bytes)", len(b1), len(b2))
	}
}
