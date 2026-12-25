// Why: the 16-bit slice primitives in std.simd dispatch across CPU feature
// widths (AVX-512BW, AVX2, baseline 128-bit, and freestanding fallbacks), so
// every path must compile cleanly and match Go's exact specification.
//
// What: TestSTDSIMD_Units16Diff (comparing host and forced-baseline paths to
// Go across lengths, offsets, random slices, and adversarial needles) and
// TestSTDSIMD_Units16Targets (cross-target check including freestanding E1108
// guard verification).
//
// How: uses s8Run with sdFixtures forcing Cpu().Has("avx2")/"avx512bw" false on
// simd/units16.mk, plus mk check across windows/linux/aarch64/freestanding.

package std

import (
	"fmt"
	"math/rand"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

func goIndexUnit16(s []uint16, u uint16) int {
	for i, v := range s {
		if v == u {
			return i
		}
	}
	return -1
}

func goCount16(s []uint16, u uint16) int {
	n := 0
	for _, v := range s {
		if v == u {
			n++
		}
	}
	return n
}

func goPrefilterPair16(hay []uint16, nlen, off0 int, u0 uint16, off1 int, u1 uint16) int {
	if nlen <= 0 || len(hay) < nlen || off0 < 0 || off0 >= nlen || off1 < 0 || off1 >= nlen {
		return -1
	}
	limit := len(hay) - nlen + 1
	for i := 0; i < limit; i++ {
		if hay[i+off0] == u0 && hay[i+off1] == u1 {
			return i
		}
	}
	return -1
}

func goIndexSub16(hay, sub []uint16) int {
	if len(sub) == 0 {
		return 0
	}
	if len(sub) > len(hay) {
		return -1
	}
	for i := 0; i <= len(hay)-len(sub); i++ {
		if slices.Equal(hay[i:i+len(sub)], sub) {
			return i
		}
	}
	return -1
}

func TestSTDSIMD_Units16Diff(t *testing.T) {
	rng := rand.New(rand.NewSource(20261201))
	type subCase struct {
		hay []uint16
		sub []uint16
	}
	var cases []subCase
	lens := []int{0, 1, 7, 8, 9, 15, 16, 17, 31, 32, 33, 63, 64, 65, 127, 128, 129, 199, 256, 299}
	for _, n := range lens {
		hay := make([]uint16, n)
		for i := range hay {
			hay[i] = uint16(rng.Intn(8)) + 0xD800
		}
		var sub []uint16
		if n >= 5 {
			start := n / 2
			sub = append([]uint16(nil), hay[start:start+min(5, n-start)]...)
		} else if n > 0 {
			sub = []uint16{hay[n-1]}
		}
		cases = append(cases, subCase{hay: hay, sub: sub})
	}
	// Periodic and mismatched needles exercising TwoWay16 fallback and edges.
	repHay := make([]uint16, 280)
	for i := range repHay {
		repHay[i] = 0x0041
	}
	repHay[275] = 0x0042
	repSub := []uint16{0x0041, 0x0041, 0x0041, 0x0041, 0x0041, 0x0042}
	cases = append(cases, subCase{hay: repHay, sub: repSub})
	cases = append(cases, subCase{hay: repHay, sub: []uint16{0x0041, 0x0041, 0x0043}})

	var src strings.Builder
	var want strings.Builder
	src.WriteString("import std.simd\n\n")
	src.WriteString("OptVal(o: ?int): int {\n")
	src.WriteString("    match o {\n")
	src.WriteString("        some(v) { return v }\n")
	src.WriteString("        none { return -1 }\n")
	src.WriteString("    }\n")
	src.WriteString("}\n\n")
	src.WriteString("export Main(sys: &System): WriteError!void {\n")
	src.WriteString("    dummy := [u16(0)]\n")
	src.WriteString("    empty := dummy[0..0]\n")

	writeSlice := func(name string, xs []uint16) {
		if len(xs) == 0 {
			fmt.Fprintf(&src, "    %s := empty\n", name)
			return
		}
		fmt.Fprintf(&src, "    %s_arr: [%d]u16 = [", name, len(xs))
		for j, v := range xs {
			if j > 0 {
				src.WriteString(", ")
			}
			fmt.Fprintf(&src, "u16(%d)", v)
		}
		src.WriteString("]\n")
		fmt.Fprintf(&src, "    %s := %s_arr[..]\n", name, name)
	}

	for ci, c := range cases {
		hName := fmt.Sprintf("h%d", ci)
		sName := fmt.Sprintf("s%d", ci)
		writeSlice(hName, c.hay)
		writeSlice(sName, c.sub)

		var uProbe uint16 = 0xD803
		var uMiss uint16 = 0xFFFF
		off0, off1 := 0, max(0, len(c.sub)-1)
		var p0, p1 uint16
		if len(c.sub) > 0 {
			p0, p1 = c.sub[off0], c.sub[off1]
		}
		nlen := len(c.sub)
		if nlen == 0 {
			nlen = 2
			off1 = 1
		}

		fmt.Fprintf(&src, "    c%d_a := OptVal(simd.IndexUnit16(%s, u16(%d)))\n", ci, hName, uProbe)
		fmt.Fprintf(&src, "    c%d_b := OptVal(simd.IndexUnit16(%s, u16(%d)))\n", ci, hName, uMiss)
		fmt.Fprintf(&src, "    c%d_c := simd.Count16(%s, u16(%d))\n", ci, hName, uProbe)
		fmt.Fprintf(&src, "    c%d_d := simd.Equal16(%s, %s)\n", ci, hName, hName)
		fmt.Fprintf(&src, "    c%d_e := OptVal(simd.PrefilterPair16(%s, %d, %d, u16(%d), %d, u16(%d)))\n",
			ci, hName, nlen, off0, p0, off1, p1)
		fmt.Fprintf(&src, "    c%d_f := OptVal(simd.IndexSub16(%s, %s))\n", ci, hName, sName)
		fmt.Fprintf(&src, "    try sys.Print(\"%d:{a},{b},{c},{d},{e},{f}\\n\", (a: c%d_a, b: c%d_b, c: c%d_c, d: c%d_d, e: c%d_e, f: c%d_f))\n",
			ci, ci, ci, ci, ci, ci, ci)

		fmt.Fprintf(&want, "%d:%d,%d,%d,true,%d,%d\n",
			ci,
			goIndexUnit16(c.hay, uProbe),
			goIndexUnit16(c.hay, uMiss),
			goCount16(c.hay, uProbe),
			goPrefilterPair16(c.hay, nlen, off0, p0, off1, p1),
			goIndexSub16(c.hay, c.sub),
		)
	}
	src.WriteString("}\n")

	wantStr := want.String()
	avx512Off := sdForce{file: "simd/units16.mk", old: `Cpu().Has("avx512bw")`, new: "false", count: 4}
	avx2Off := sdForce{file: "simd/units16.mk", old: `Cpu().Has("avx2")`, new: "false", count: 4}
	modes := []struct {
		name   string
		forces []sdForce
	}{
		{name: "host", forces: nil},
		{name: "avx2", forces: []sdForce{avx512Off}},
		{name: "baseline128", forces: []sdForce{avx512Off, avx2Off}},
	}
	for _, m := range modes {
		t.Run(m.name, func(t *testing.T) {
			fx := sdFixtures(t, m.forces)
			got := s8Run(t, fx, src.String(), false)
			if got != wantStr {
				t.Errorf("%s mismatch:\ngot:\n%s\nwant:\n%s", m.name, got, wantStr)
			}
		})
	}
}

func TestSTDSIMD_Units16Targets(t *testing.T) {
	body := "    a := [u16(1), u16(2), u16(3), u16(4), u16(5), u16(6), u16(7), u16(8)]\n" +
		"    b := [u16(1), u16(2), u16(3), u16(4), u16(5), u16(6), u16(7), u16(8)]\n" +
		"    _ = simd.IndexUnit16(a[..], u16(5))\n" +
		"    _ = simd.Equal16(a[..], b[..])\n" +
		"    _ = simd.Count16(a[..], u16(2))\n" +
		"    _ = simd.PrefilterPair16(a[..], 3, 0, u16(2), 2, u16(4))\n" +
		"    _ = simd.IndexSub16(a[..], a[3..6])\n"
	mainSrc := "import std.simd\n\nexport Main(sys: &System): WriteError!void {\n" + body + "    try sys.Print(\"ok\", ())\n}\n"
	freeSrc := "import std.simd\n\nexport extern MkEntry() {\n" + body + "}\n"

	check := func(t *testing.T, fx map[string]string, src, target string) (string, int) {
		root := t.TempDir()
		stdDir := copyStd(t, root, fx)
		if err := os.WriteFile(filepath.Join(root, "main.mk"), []byte(src), 0o644); err != nil {
			t.Fatal(err)
		}
		return mkCmd(t, root, stdDir, "check", "--target", target, "main.mk")
	}

	for _, target := range []string{"x86_64-windows", "x86_64-linux", "aarch64-linux"} {
		t.Run(target, func(t *testing.T) {
			t.Parallel()
			if out, status := check(t, nil, mainSrc, target); status != 0 {
				t.Errorf("mk check --target %s: exit %d\n%s", target, status, out)
			}
		})
	}
	t.Run("x86_64-freestanding", func(t *testing.T) {
		t.Parallel()
		if out, status := check(t, nil, freeSrc, "x86_64-freestanding"); status != 0 {
			t.Errorf("mk check --target x86_64-freestanding: exit %d\n%s", status, out)
		}
	})
	t.Run("freestanding-control", func(t *testing.T) {
		t.Parallel()
		b, err := os.ReadFile(filepath.Join("simd", "units16.mk"))
		if err != nil {
			t.Fatal(err)
		}
		const fork = "if Target.os == .Freestanding {"
		if n := strings.Count(string(b), fork); n != 4 {
			t.Fatalf("simd/units16.mk holds %q %d times, want 4", fork, n)
		}
		ctl := map[string]string{
			"simd/units16.mk": strings.ReplaceAll(string(b), fork, "if false {"),
		}
		out, status := check(t, ctl, freeSrc, "x86_64-freestanding")
		if status == 0 || !strings.Contains(out, "E1108") || !strings.Contains(out, "std/simd/units16.mk") {
			t.Errorf("control: exit %d, want E1108 in std/simd/units16.mk\n%s", status, out)
		}
	})
}
