package format

import "testing"

func TestFormatGPUAndShader(t *testing.T) {
	t.Parallel()
	in := `gpu var Slots: [8]f32 = [0.0; 8]

export gpu var Counter: u32 = 0

export gpu Vec3f.Dot(self, o: Vec3f): f32 {
    return self.x * o.x
}

export shader compute(64, 1, 1) Double(x: u32) {
    _ = x
}

shader vertex TriVert(id: u32): f32 {
    return 0.0
}

shader fragment TriFrag(c: f32): f32 {
    return c
}
`
	out1, err := Source("gpu.mk", []byte(in))
	if err != nil {
		t.Fatalf("format pass 1 failed: %v", err)
	}
	if string(out1) != in {
		t.Fatalf("formatted mismatch:\ngot:\n%s\nwant:\n%s", string(out1), in)
	}
	out2, err := Source("gpu.mk", out1)
	if err != nil {
		t.Fatalf("format pass 2 failed: %v", err)
	}
	if string(out2) != string(out1) {
		t.Fatalf("format not idempotent:\npass1:\n%s\npass2:\n%s", string(out1), string(out2))
	}
}
