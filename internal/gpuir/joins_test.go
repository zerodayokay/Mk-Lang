// Why: a chain of tests jumps to one shared else, and copying that else at
// every jump doubled a shader with each guard: twelve guards gave megabytes.
//
// What: TestGuardsGrowLinearly (guards and else-if arms in `&&`, comma and
// `is` form) and TestCommaCostsAnd.
//
// How: the size is the printed module's lines at n, 2n and 4n guards; a copy
// per jump multiplies them, a shared block adds the same again.

package gpuir

import (
	"fmt"
	"strings"
	"testing"
)

// guardLines is the size of a shader whose helper has n guards or arms.
func guardLines(t *testing.T, shape, cond string, n int) int {
	t.Helper()
	var b strings.Builder
	b.WriteString("gpu P(k: u32, j: u32): u32 {\n\tvar r: u32 = 0\n")
	for i := range n {
		c := strings.NewReplacer("#", fmt.Sprint(i), "~", fmt.Sprint(i*3+2)).Replace(cond)
		switch shape {
		case "return":
			fmt.Fprintf(&b, "\tif %s {\n\t\treturn %d\n\t}\n\tr += j\n", c, i+1)
		case "plain":
			fmt.Fprintf(&b, "\tif %s {\n\t\tr += %d\n\t}\n", c, i+1)
		case "else":
			if i == 0 {
				b.WriteString("\t")
			} else {
				b.WriteString(" else ")
			}
			fmt.Fprintf(&b, "if %s {\n\t\tr = %d\n\t}", c, i+1)
		}
	}
	if shape == "else" {
		b.WriteString(" else {\n\t\tr = 99\n\t\tr += j\n\t\tr *= k\n\t}")
	}
	b.WriteString("\n\treturn r\n}\n")
	src := b.String() + `
shader compute(8, 1, 1) Cs(gid: gpu.GlobalId, dst: gpu.StorageMut[0, 1, u32]) {
	i := gid.xyz.x
	dst[i] = P(i, i + 1)
}
Host() {
	_ = gpu.ShaderOf(Cs)
}
`
	m, ds := compileShaderFromSrc(t, src, "m.Cs")
	if len(ds) != 0 || m == nil {
		t.Fatalf("%s, %s, %d: %v", shape, cond, n, ds)
	}
	return strings.Count(m.String(), "\n")
}

func TestGuardsGrowLinearly(t *testing.T) {
	t.Parallel()
	for _, shape := range []string{"return", "plain", "else"} {
		for _, cond := range []string{"k > # && j < ~ && k != j", "k > #, j < ~, k != j", "k is #..~, j is # | ~", "k > # || j < ~"} {
			t.Run(shape+" "+cond, func(t *testing.T) {
				t.Parallel()
				a, b, c := guardLines(t, shape, cond, 3), guardLines(t, shape, cond, 6), guardLines(t, shape, cond, 12)
				if c-b > 2*(b-a)+4 {
					t.Errorf("lines at 3, 6 and 12: %d, %d, %d", a, b, c)
				}
			})
		}
	}
}

// TestCommaCostsAnd: a comma list that binds nothing is its `&&` form.
func TestCommaCostsAnd(t *testing.T) {
	t.Parallel()
	for _, shape := range []string{"return", "plain", "else"} {
		and, comma := guardLines(t, shape, "k > # && j < ~", 5), guardLines(t, shape, "k > #, j < ~", 5)
		if comma > and {
			t.Errorf("%s: comma %d lines, && %d", shape, comma, and)
		}
	}
}
