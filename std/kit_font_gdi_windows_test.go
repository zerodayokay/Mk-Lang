// Why: a reader that misunderstands the format agrees with itself in every
// test of its own.
//
// What: TestFontGdi compares kits/font with GDI, the font code of Windows, for
// every glyph of four installed fonts: characters, widths and outlines.
//
// How: GDI hands out the bytes of a font it has selected, so both read the
// same file. At a height of one pixel for each unit GDI gives outlines in font
// units, not hinted. It leaves out the line that closes a contour and may
// start elsewhere, so the segments of a glyph are compared as sorted lists.
// Pointers go through reflect, so no unsafe import.

package std

import (
	"bufio"
	"encoding/binary"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"reflect"
	"runtime"
	"slices"
	"strings"
	"syscall"
	"testing"
)

const fontManifest = `const Package = pkg.Package(
    name: "dump",
    mk: "0.14",
    bins: [pkg.Bin(name: "dump", root: ".", subsystem: "console")],
    deps: [pkg.Dep(name: "font", kit: "font")],
)
`

// The driver prints "f" units glyphs, "c" character glyph, "g" glyph width and
// "s" with the three points of a segment and whether it is a line.
const fontDriver = `import font
import std.fs

export Main(sys: &System): font.Error|fs.Error|WriteError!void {
    data := try fs.ReadBytes(sys.arena, sys.io, sys.args[1])
    face := try font.Face.Open(data, Cast[int](sys.args[2].ParseInt() else return))
    try sys.Print("f {u} {n}\n", (u: face.units, n: face.Count()))
    for x in 1..0x10000 {
        if x >= 0xD800 && x < 0xE000 { continue }
        if g := face.Glyph(Cast[char](Cast[u32](x))) {
            try sys.Print("c {x} {g}\n", (x, g))
        }
    }
    for g in 0..face.Count() {
        var a := try sys.arena.Sub()
        defer a.Free()
        try sys.Print("g {g} {w}\n", (g, w: try face.Advance(g)))
        o := try face.Outline(&a, g)
        var all := o.Segments()
        for s := all.Next() {
            try sys.Print("s {ax} {ay} {bx} {by} {cx} {cy} {l}\n", (
                ax: s.a.x, ay: s.a.y, bx: s.b.x, by: s.b.y, cx: s.c.x, cy: s.c.y,
                l: if s.line { 1 } else { 0 },
            ))
        }
    }
}
`

// fontSegment is a, b, c as x and y each. b is zero for a line.
type fontSegment struct {
	p    [6]float64
	line bool
}

type fontFacts struct {
	units    int
	chars    map[int]int
	widths   []int
	outlines [][]fontSegment
}

func TestFontGdi(t *testing.T) {
	repo, err := filepath.Abs("..")
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	for name, text := range map[string]string{"pkg.mk": fontManifest, "main.mk": fontDriver} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(text), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	exe := filepath.Join(dir, "dump.exe")
	env := []string{"MK_KITS=" + filepath.Join(repo, "kits"), "MK_CACHE=" + t.TempDir()}
	if log, code := mkCmdEnv(t, dir, filepath.Join(repo, "std"), env, "build", "--release", "-j", "2", "-o", exe, "."); code != 0 {
		if strings.Contains(log, "no usable LLVM") {
			t.Skipf("needs the LLVM toolchain: %s", log)
		}
		t.Fatalf("mk build exited %d\n%s", code, log)
	}
	// A context belongs to the thread that made it.
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	// Cambria Math is the second font of a collection. GDI takes another font
	// for one that is not installed, which serves as well.
	for _, name := range []string{"Segoe UI", "Arial", "Times New Roman", "Cambria Math"} {
		dc := newGdiFont(t, name)
		data, index := dc.file(t)
		path := filepath.Join(dir, "font.bin")
		if err := os.WriteFile(path, data, 0o600); err != nil {
			t.Fatal(err)
		}
		run := runNative(t, exe, "", path, fmt.Sprint(index))
		if run.code != 0 {
			t.Fatalf("%s: exit %d\n%s", name, run.code, run.stderr)
		}
		facts := readFontFacts(t, run.stdout)
		dc.choose(t, facts.units)
		wrong := 0
		report := func(format string, args ...any) {
			if wrong++; wrong <= 10 {
				t.Errorf(name+": "+format, args...)
			}
		}
		for c := 1; c < 0x10000; c++ {
			if c >= 0xD800 && c < 0xE000 {
				continue
			}
			if got, want := facts.chars[c], dc.glyph(c); got != want {
				report("U+%04X is glyph %d, GDI has %d", c, got, want)
			}
		}
		segments := 0
		for g, got := range facts.outlines {
			want, width := dc.outline(t, g)
			if width != facts.widths[g] {
				report("glyph %d is %d wide, GDI has %d", g, facts.widths[g], width)
			}
			segments += len(want)
			if at := fontDifference(got, want); at != "" {
				report("glyph %d: %s", g, at)
			}
		}
		t.Logf("%s: %d glyphs, %d segments, %d characters", name, len(facts.outlines), segments, len(facts.chars))
		if segments == 0 {
			t.Errorf("%s: nothing compared", name)
		}
		dc.close()
	}
}

func readFontFacts(t *testing.T, text string) fontFacts {
	t.Helper()
	facts := fontFacts{chars: map[int]int{}}
	lines := bufio.NewScanner(strings.NewReader(text))
	glyph := 0
	for lines.Scan() {
		s := lines.Text()
		var a, b int
		var err error
		switch s[0] {
		case 'f':
			_, err = fmt.Sscanf(s, "f %d %d", &facts.units, &b)
			facts.widths = make([]int, b)
			facts.outlines = make([][]fontSegment, b)
		case 'c':
			_, err = fmt.Sscanf(s, "c %d %d", &a, &b)
			facts.chars[a] = b
		case 'g':
			_, err = fmt.Sscanf(s, "g %d %d", &glyph, &b)
			facts.widths[glyph] = b
		case 's':
			var g fontSegment
			p := &g.p
			_, err = fmt.Sscanf(s, "s %g %g %g %g %g %g %d", &p[0], &p[1], &p[2], &p[3], &p[4], &p[5], &a)
			g.line = a == 1
			facts.outlines[glyph] = append(facts.outlines[glyph], g)
		}
		if err != nil {
			t.Fatalf("%q: %v", s, err)
		}
	}
	return facts
}

// fontNear is wider than the 1/64 of a unit that GDI rounds scaled parts to.
const fontNear = 0.02

// fontDifference says where two outlines differ, or nothing.
func fontDifference(got, want []fontSegment) string {
	tidy := func(list []fontSegment) []fontSegment {
		var out []fontSegment
		for _, s := range list {
			if s.line {
				s.p[2], s.p[3] = 0, 0
				if s.p[0] == s.p[4] && s.p[1] == s.p[5] {
					continue
				}
			}
			out = append(out, s)
		}
		slices.SortFunc(out, func(a, b fontSegment) int {
			for _, i := range []int{0, 1, 4, 5, 2, 3} {
				if d := a.p[i] - b.p[i]; math.Abs(d) > fontNear {
					return int(math.Copysign(1, d))
				}
			}
			return 0
		})
		return out
	}
	got, want = tidy(got), tidy(want)
	if len(got) != len(want) {
		return fmt.Sprintf("%d segments, GDI has %d", len(got), len(want))
	}
	for i := range got {
		same := got[i].line == want[i].line
		for k := range got[i].p {
			same = same && math.Abs(got[i].p[k]-want[i].p[k]) <= fontNear
		}
		if !same {
			return fmt.Sprintf("segment %v, GDI has %v", got[i], want[i])
		}
	}
	return ""
}

const (
	gdiCollection = uintptr(0x66637474) // "ttcf"
	gdiFail       = uint32(0xFFFFFFFF)
)

var (
	gdiFonts          = syscall.NewLazyDLL("gdi32.dll")
	gdiCreateContext  = gdiFonts.NewProc("CreateCompatibleDC")
	gdiCreateFont     = gdiFonts.NewProc("CreateFontW")
	gdiSelect         = gdiFonts.NewProc("SelectObject")
	gdiGetFontData    = gdiFonts.NewProc("GetFontData")
	gdiGetOutline     = gdiFonts.NewProc("GetGlyphOutlineW")
	gdiGetIndices     = gdiFonts.NewProc("GetGlyphIndicesW")
	gdiDelete         = gdiFonts.NewProc("DeleteObject")
	gdiDeleteContext  = gdiFonts.NewProc("DeleteDC")
	gdiIdentityMatrix = [4]uint32{1 << 16, 0, 0, 1 << 16}
)

// gdiFont is a context with one font selected.
type gdiFont struct {
	name     string
	dc, font uintptr
}

func newGdiFont(t *testing.T, name string) *gdiFont {
	t.Helper()
	dc, _, err := gdiCreateContext.Call(0)
	if dc == 0 {
		t.Fatalf("CreateCompatibleDC: %v", err)
	}
	f := &gdiFont{name: name, dc: dc}
	f.choose(t, 1000)
	return f
}

// choose selects the font at size pixels for each em.
func (f *gdiFont) choose(t *testing.T, size int) {
	t.Helper()
	name, err := syscall.UTF16PtrFromString(f.name)
	if err != nil {
		t.Fatal(err)
	}
	const normal, anyCharset, onlyTrueType = 400, 1, 7
	font, _, err := gdiCreateFont.Call(uintptr(-size), 0, 0, 0, normal, 0, 0, 0, anyCharset, onlyTrueType, 0, 0, 0, reflect.ValueOf(name).Pointer())
	runtime.KeepAlive(name)
	if font == 0 {
		t.Fatalf("CreateFontW: %v", err)
	}
	gdiSelect.Call(f.dc, font)
	if f.font != 0 {
		gdiDelete.Call(f.font)
	}
	f.font = font
}

func (f *gdiFont) close() {
	gdiDeleteContext.Call(f.dc)
	gdiDelete.Call(f.font)
}

// file returns the bytes of the font's file and its number in there.
func (f *gdiFont) file(t *testing.T) ([]byte, int) {
	t.Helper()
	one, _, _ := gdiGetFontData.Call(f.dc, 0, 0, 0, 0)
	whole, _, _ := gdiGetFontData.Call(f.dc, gdiCollection, 0, 0, 0)
	table, size := uintptr(0), uint32(one)
	if uint32(whole) != gdiFail {
		table, size = gdiCollection, uint32(whole)
	}
	if size == gdiFail || size == 0 {
		t.Fatalf("%s: GetFontData gives nothing", f.name)
	}
	data := make([]byte, size)
	if n, _, _ := gdiGetFontData.Call(f.dc, table, 0, reflect.ValueOf(data).Pointer(), uintptr(size)); uint32(n) != size {
		t.Fatalf("%s: GetFontData gives %d bytes of %d", f.name, uint32(n), size)
	}
	if table != 0 {
		for i := range int(binary.BigEndian.Uint32(data[8:])) {
			if binary.BigEndian.Uint32(data[12+4*i:]) == uint32(whole-one) {
				return data, i
			}
		}
		t.Fatalf("%s: no font of the collection starts at %d", f.name, whole-one)
	}
	return data, 0
}

// glyph is the glyph of a character, 0 for none.
func (f *gdiFont) glyph(c int) int {
	text, out := []uint16{uint16(c)}, []uint16{0}
	const markMissing = 1
	gdiGetIndices.Call(f.dc, reflect.ValueOf(text).Pointer(), 1, reflect.ValueOf(out).Pointer(), markMissing)
	runtime.KeepAlive(text)
	if out[0] == 0xFFFF {
		return 0
	}
	return int(out[0])
}

func (f *gdiFont) outline(t *testing.T, glyph int) ([]fontSegment, int) {
	t.Helper()
	const native, byIndex, unhinted = 0x2, 0x80, 0x100
	metrics := make([]byte, 20)
	// get fills the buffer; for none it gives the size that one needs.
	get := func(buffer []byte) uint32 {
		n, _, _ := gdiGetOutline.Call(f.dc, uintptr(glyph), native|byIndex|unhinted, reflect.ValueOf(metrics).Pointer(), uintptr(len(buffer)), reflect.ValueOf(buffer).Pointer(), reflect.ValueOf(&gdiIdentityMatrix).Pointer())
		runtime.KeepAlive(metrics)
		runtime.KeepAlive(buffer)
		return uint32(n)
	}
	size := get(nil)
	width := int(int16(binary.LittleEndian.Uint16(metrics[16:])))
	if size == gdiFail {
		t.Fatalf("%s: GDI has no outline for glyph %d", f.name, glyph)
	}
	if size == 0 {
		return nil, width
	}
	data := make([]byte, size)
	if get(data) != size {
		t.Fatalf("%s: GDI changed its mind about glyph %d", f.name, glyph)
	}
	var out []fontSegment
	at := func(b []byte) [2]float64 {
		x, y := int32(binary.LittleEndian.Uint32(b)), int32(binary.LittleEndian.Uint32(b[4:]))
		return [2]float64{float64(x) / 65536, float64(y) / 65536}
	}
	add := func(a, b, c [2]float64, line bool) {
		out = append(out, fontSegment{[6]float64{a[0], a[1], b[0], b[1], c[0], c[1]}, line})
	}
	for len(data) > 0 {
		// A header with the size and the first point, then runs of points that
		// are all lines or all curves.
		n := binary.LittleEndian.Uint32(data)
		start := at(data[8:])
		pen, runs := start, data[16:n]
		data = data[n:]
		for len(runs) > 0 {
			lines, count := binary.LittleEndian.Uint16(runs) == 1, int(binary.LittleEndian.Uint16(runs[2:]))
			points := make([][2]float64, count)
			for i := range points {
				points[i] = at(runs[4+8*i:])
			}
			runs = runs[4+8*count:]
			if lines {
				for _, p := range points {
					add(pen, p, p, true)
					pen = p
				}
				continue
			}
			for i := range count - 1 {
				end := points[i+1]
				if i+2 < count {
					end = [2]float64{(points[i][0] + end[0]) / 2, (points[i][1] + end[1]) / 2}
				}
				add(pen, points[i], end, false)
				pen = end
			}
		}
		add(pen, start, start, true)
	}
	return out, width
}
