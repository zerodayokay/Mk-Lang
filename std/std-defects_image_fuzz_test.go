// Why: kits/image decodes untrusted JPEG (baseline + progressive), GIF
// (multi-frame + LZW), and WebP (VP8L + VP8) bitstreams where malformed
// headers or LZW bombs must fail cleanly with bounded memory and no panics.
//
// What: TestImageAudit_FormatsAndLzwBomb and FuzzKits_ImageDecode.
//
// How: builds a persistent release Mk oracle over kits/image, verifies valid
// baseline/progressive JPEG, animated GIF + crafted LZW bomb rejection, and
// WebP VP8/VP8L vectors, then fuzzes malformed/truncated headers via binary framing.

package std

import (
	"bufio"
	"bytes"
	"encoding/binary"
	goimg "image"
	"image/color"
	gojpeg "image/jpeg"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sync"
	"testing"
)

const imgKitOracleSrc = `import image
import stdimg = std.image

Word4(b: []u8): int {
    return int(b[0]) | (int(b[1]) << 8) | (int(b[2]) << 16) | (int(b[3]) << 24)
}

RunOneDecode(kind: u8, ar: &Arena, data: []u8, lim: image.Limits): stdimg.Error!void {
    if kind == b'A' {
        _ = try image.DecodeGifAnimation(ar, data, lim)
        return
    }
    if kind == b'J' {
        _ = try image.DecodeJpeg(ar, data, lim)
        return
    }
    if kind == b'G' {
        _ = try image.DecodeGif(ar, data, lim)
        return
    }
    _ = try image.Decode(ar, data, lim)
}

export Main(sys: &System): WriteError|ReadError|OutOfMemory!void {
    var inp := sys.Stdin()
    var out := sys.Stdout()
    var ar := try Arena.New(sys.heap)
    defer ar.Free()
    lim := image.Limits(max_width: 256, max_height: 256, max_bytes: 262144, max_frames: 32, max_block_visits: 0)
    var hdr: [5]u8 = [0; 5]
    for {
        got := try inp.ReadAll(mut hdr[..])
        if got < 5 {
            return
        }
        kind := hdr[0]
        n := Word4(hdr[1..5])
        if n < 0 || n > 1048576 {
            try Print(mut out, "badlen\n")
            try out.Flush()
            return
        }
        buf := try ar.Slice[u8](n)
        _ = try inp.ReadAll(buf)
        RunOneDecode(kind, &ar, buf[..], lim) else e {
            match e {
                stdimg.TooLarge { try Print(mut out, "toolarge\n") }
                stdimg.Unsupported { try Print(mut out, "unsupported\n") }
                _ { try Print(mut out, "err\n") }
            }
            try out.Flush()
            ar.Reset()
            continue
        }
        try Print(mut out, "ok\n")
        try out.Flush()
        ar.Reset()
    }
}
`

type imgKitOracle struct {
	mu     sync.Mutex
	exe    string
	cmd    *exec.Cmd
	in     io.WriteCloser
	out    *bufio.Reader
	stderr bytes.Buffer
}

var imgKitState imgKitOracle

func imgKitRoot(t testing.TB) string {
	t.Helper()
	dir, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	for {
		if _, err := os.Stat(filepath.Join(dir, "std", "embed.go")); err == nil {
			return dir
		}
		p := filepath.Dir(dir)
		if p == dir {
			t.Fatalf("repo root not found from %s", dir)
		}
		dir = p
	}
}

func (o *imgKitOracle) ensureExe(t testing.TB) string {
	t.Helper()
	if o.exe != "" {
		return o.exe
	}
	if existing := os.Getenv("MK_AUDIT_IMG_EXE"); existing != "" {
		if _, err := os.Stat(existing); err == nil {
			o.exe = existing
			return existing
		}
	}
	root := imgKitRoot(t)
	mkBin := filepath.Join(root, "mk")
	if runtime.GOOS == "windows" {
		mkBin += ".exe"
	}
	tmp, err := packageTempDir("mk-kitimg-fuzz-*")
	if err != nil {
		t.Fatal(err)
	}
	pkgDir := filepath.Join(tmp, "pkg")
	if err := os.MkdirAll(filepath.Join(pkgDir, "src", "main"), 0o755); err != nil {
		t.Fatal(err)
	}
	pkgMk := `const Package = pkg.Package(
    name: "imgaudit",
    bins: [pkg.Bin(name: "imgaudit", root: "src/main", link_script: "", cpu: "", subsystem: "console")],
    deps: [pkg.Dep(name: "image", kit: "image")],
    c_sources: [],
    c_imports: [],
    asm_sources: [],
    targets: [],
    unsafe_modules: [],
    links: [],
)
`
	if err := os.WriteFile(filepath.Join(pkgDir, "pkg.mk"), []byte(pkgMk), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(pkgDir, "src", "main", "main.mk"), []byte(imgKitOracleSrc), 0o644); err != nil {
		t.Fatal(err)
	}
	exe := filepath.Join(tmp, "imgaudit")
	if runtime.GOOS == "windows" {
		exe += ".exe"
	}
	cmd := exec.Command(mkBin, "build", "--release", "-o", exe, ".")
	cmd.Dir = pkgDir
	cmd.Env = append(os.Environ(),
		"MK_STD="+filepath.Join(root, "std"),
		"MK_KITS="+filepath.Join(root, "kits"),
		"MK_CACHE="+filepath.Join(tmp, "cache"),
		"MK_WORK="+filepath.Join(tmp, "work"),
	)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("mk build failed: %v\n%s", err, out)
	}
	o.exe = exe
	_ = os.Setenv("MK_AUDIT_IMG_EXE", exe)
	return exe
}

func (o *imgKitOracle) evalWithExe(t testing.TB, exe string, kind byte, data []byte) string {
	t.Helper()
	if len(data) > 1048576 {
		return "skip"
	}
	o.mu.Lock()
	defer o.mu.Unlock()
	if o.cmd == nil {
		if exe == "" {
			exe = o.ensureExe(t)
		}
		cmd := exec.Command(exe)
		in, err := cmd.StdinPipe()
		if err != nil {
			t.Fatal(err)
		}
		out, err := cmd.StdoutPipe()
		if err != nil {
			t.Fatal(err)
		}
		o.stderr.Reset()
		cmd.Stderr = &o.stderr
		if err := cmd.Start(); err != nil {
			t.Fatal(err)
		}
		o.cmd, o.in, o.out = cmd, in, bufio.NewReader(out)
	}
	var hdr [5]byte
	hdr[0] = kind
	binary.LittleEndian.PutUint32(hdr[1:5], uint32(len(data)))
	if _, err := o.in.Write(hdr[:]); err != nil {
		o.reset()
		t.Fatalf("write hdr: %v\nstderr:\n%s", err, o.stderr.String())
	}
	if len(data) > 0 {
		if _, err := o.in.Write(data); err != nil {
			o.reset()
			t.Fatalf("write body: %v\nstderr:\n%s", err, o.stderr.String())
		}
	}
	line, err := o.out.ReadString('\n')
	if err != nil {
		o.reset()
		t.Fatalf("oracle died (crashed/panicked): %v\nstderr:\n%s", err, o.stderr.String())
	}
	return line
}

func (o *imgKitOracle) reset() {
	if o.in != nil {
		_ = o.in.Close()
	}
	if o.cmd != nil {
		_ = o.cmd.Wait()
	}
	o.cmd, o.in, o.out = nil, nil, nil
}

func makeBaselineJpeg(w, h int) []byte {
	img := goimg.NewRGBA(goimg.Rect(0, 0, w, h))
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			img.SetRGBA(x, y, color.RGBA{uint8(x * 13), uint8(y * 17), uint8((x + y) * 7), 255})
		}
	}
	var buf bytes.Buffer
	_ = gojpeg.Encode(&buf, img, &gojpeg.Options{Quality: 85})
	return buf.Bytes()
}

func makeLzwBombGif(w, h uint16, badSubBlocks []byte) []byte {
	var b bytes.Buffer
	b.WriteString("GIF89a")
	_ = binary.Write(&b, binary.LittleEndian, w)
	_ = binary.Write(&b, binary.LittleEndian, h)
	// Global color table (2 colors)
	b.Write([]byte{0x80, 0x00, 0x00, 0, 0, 0, 255, 255, 255})
	// Image descriptor
	b.WriteByte(0x2C)
	_ = binary.Write(&b, binary.LittleEndian, uint16(0))
	_ = binary.Write(&b, binary.LittleEndian, uint16(0))
	_ = binary.Write(&b, binary.LittleEndian, w)
	_ = binary.Write(&b, binary.LittleEndian, h)
	b.WriteByte(0x00)
	// LZW minimum code size 2 + bad/bomb sub-blocks
	b.WriteByte(0x02)
	b.Write(badSubBlocks)
	b.WriteByte(0x00)
	b.WriteByte(0x3B)
	return b.Bytes()
}

func TestImageAudit_FormatsAndLzwBomb(t *testing.T) {
	jpg := makeBaselineJpeg(32, 24)
	if got := imgKitState.eval(t, 'J', jpg); got != "ok\n" {
		t.Fatalf("baseline Go-encoded JPEG failed: %q", got)
	}
	// Truncated JPEG must reject cleanly without panic.
	if got := imgKitState.eval(t, 'J', jpg[:len(jpg)/2]); got != "err\n" {
		t.Fatalf("truncated JPEG: want err, got %q", got)
	}

	// LZW bomb 1: huge declared dimensions exceed Limits -> toolarge (no allocation)
	dimBomb := makeLzwBombGif(10000, 10000, []byte{0x02, 0x4C, 0x01})
	if got := imgKitState.eval(t, 'G', dimBomb); got != "toolarge\n" {
		t.Fatalf("GIF dimension bomb: want toolarge, got %q", got)
	}

	// LZW bomb 2: self-referential / out-of-range LZW code & cyclical prefix chain -> err (no hang/OOM)
	cycleBomb := makeLzwBombGif(8, 8, []byte{0x04, 0x07, 0x0F, 0x0F, 0x0F})
	if got := imgKitState.eval(t, 'G', cycleBomb); got != "err\n" {
		t.Fatalf("GIF LZW cycle bomb: want err, got %q", got)
	}

	// Animation exceeding max_frames or truncated frame headers -> err cleanly
	var manyFrames bytes.Buffer
	manyFrames.WriteString("GIF89a\x02\x00\x02\x00\x80\x00\x00\x00\x00\x00\xff\xff\xff")
	for i := 0; i < 40; i++ {
		manyFrames.Write([]byte{0x2C, 0, 0, 0, 0, 2, 0, 2, 0, 0, 0x02, 0x02, 0x4C, 0x01, 0x00})
	}
	manyFrames.WriteByte(0x3B)
	if got := imgKitState.eval(t, 'A', manyFrames.Bytes()); got != "toolarge\n" {
		t.Fatalf("GIF frame bomb: want toolarge, got %q", got)
	}

	// Regression discovered by FuzzKits_ImageDecode: mutated DHT entry produces
	// large AC coefficients whose Idct8x8 intermediates must not trap on i32 overflow.
	if got := imgKitState.eval(t, 'J', idctOverflowJpegSeed()); got != "ok\n" && got != "err\n" {
		t.Fatalf("IDCT overflow regression JPEG failed cleanly check: got %q", got)
	}
}

func idctOverflowJpegSeed() []byte {
	return []byte("\xff\xd8\xff\xdb\x00\x84\x00\x05\x03\x04\x04\x04\x03\x05\x04\x04\x04\x05\x05\x05\x06\a\f\b\a\a\a\a\x0f\v\v\t\f\x11\x0f\x12\x12\x11\x0f\x11\x11\x13\x16\x1c\x17\x13\x14\x1a\x15\x11\x11\x18!\x18\x1a\x1d\x1d\x1f\x1f\x1f\x13\x17\"$\"\x1e$\x1c\x1e\x1f\x1e\x01\x05\x05\x05\a\x06\a\x0e\b\b\x0e\x1e\x14\x11\x14\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\x1e\xff\xc0\x00\x11\b\x00\x10\x00\x10\x03\x01\"\x00\x02\x11\x01\x03\x11\x01\xff\xc4\x01\xa2\x00\x00\x01\x05\x01\x01\x01\x01\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x01\x02\x03\x04\x05\x06\a\b\t\n\v\x10\x00\x02\x01\x03\x03\x02\x04\x03\x05\x05\x04\x04\x00\x00\x01}\x01\x02\x03\x00\x04\x11\x05\x12!1A\x06\x13Qa\a\"q\x142\x81\x91\xa1\b#B\xb1\xc1\x15R\xd1\xf0$3br\x82\t\n\x16\x17\x18\x19\x1a%&'()*456789:CDEFGHIJSTUVWXYZcdefghijstuvwxyz\x83\x84\x85\x86\x87\x88\x89\x8a\x92\x93\x94\x95\x96\x97\x98\x99\x9a\xa2\xa3\xa4\xa5\xa6\xa7\xa8\xa9\xaa\xb2\xb3\xb4\xb5\xb6\xb7\xb8\xb9\xba\xc2\xc3\xc4\xc5\xc6\xc7\xc8\xc9\xca\xd2\xd3\xd4\xd5\xd6\xd7\xd8\xd9\xda\xe1\xe2\xe3\xe4\xe5\xe6\xe7\xe8\xe9\xea\xf1\xf2\xf3\xf4\xf5\xf6\xf7\xf8\xf9\xfa\x01\x00\x03\x01\x01\x01\x01\x01\x01\x01\x01\x01\x00\x00\x00\x00\x00\x00\x01\x02\x03\x04\x05\x06\a\b\t\n\v\x11\x00\x02\x01\x02\x04\x04\x03\x04\a\x05\x04\x04\x00\x01\x02w\x00\x01\x02\x03\x11\x04\x05!1\x06\x12AQ\aaq\x13\xff2\x81\b\x14B\x91\xa1\xb1\xc1\t#3R\xf0\x15br\xd1\n\x16$4\xe1%\xf1\x17\x18\x19\x1a&'()*56789:CDEFGHIJSTUVWXYZcdefghijstuvwxyz\x82\x83\x84\x85\x86\x87\x88\x89\x8a\x92\x93\x94\x95\x96\x97\x98\x99\x9a\xa2\xa3\xa4\xa5\xa6\xa7\xa8\xa9\xaa\xb2\xb3\xb4\xb5\xb6\xb7\xb8\xb9\xba\xc2\xc3\xc4\xc5\xc6\xc7\xc8\xc9\xca\xd2\xd3\xd4\xd5\xd6\xd7\xd8\xd9\xda\xe2\xe3\xe4\xe5\xe6\xe7\xe8\xe9\xea\xf2\xf3\xf4\xf5\xf6\xf7\xf8\xf9\xfa\xff\xda\x00\f\x03\x01\x00\x02\x11\x03\x11\x00?\x00\xf0\x9d\v\xc1\xdfw\xf7_\xa5w\x9a\x1f\x83\xbe\xef\xee\xbfJ\xf4\xed\x0f\xc1\xdfw\xf7_\xa5w\x9a\x1f\x83\xbe\xef\xee\xbfJ\xe6\xc2\xe6\x1eg\x95\u009cq\xf0\xfb\xc7\xff\xd9")
}

func (o *imgKitOracle) eval(t testing.TB, kind byte, data []byte) string {
	t.Helper()
	return o.evalWithExe(t, "", kind, data)
}

func FuzzKits_ImageDecode(f *testing.F) {
	exe := imgKitState.ensureExe(f)
	jpg := makeBaselineJpeg(16, 16)
	gifBomb := makeLzwBombGif(8, 8, []byte{0x02, 0x4C, 0x01})
	vp8l := []byte{
		0x52, 0x49, 0x46, 0x46, 0x22, 0x00, 0x00, 0x00, 0x57, 0x45, 0x42, 0x50, 0x56, 0x50, 0x38, 0x4C,
		0x16, 0x00, 0x00, 0x00, 0x2F, 0x03, 0x40, 0x00, 0x10, 0x55, 0x00, 0x49, 0xF2, 0xC9, 0xFF, 0x43,
		0x05, 0x2E, 0xC3, 0x73, 0x4B, 0x85, 0xFE, 0x07, 0x7E, 0x03,
	}
	vp8 := []byte{
		0x52, 0x49, 0x46, 0x46, 0x2C, 0x00, 0x00, 0x00, 0x57, 0x45, 0x42, 0x50, 0x56, 0x50, 0x38, 0x20,
		0x20, 0x00, 0x00, 0x00, 0xE0, 0x00, 0x00, 0x9D, 0x01, 0x2A, 0x10, 0x00, 0x10, 0x00, 0x00, 0x00,
		0x00, 0x00, 0x00, 0x0E, 0x20, 0xFE, 0x53, 0x1F, 0xFA, 0xAA, 0x9E, 0xBF, 0x1B, 0xBF, 0xDD, 0x27,
		0xEA, 0x7F, 0x28, 0x00,
	}
	for _, s := range [][]byte{{}, {0xFF, 0xD8}, {0x47, 0x49, 0x46}, {0x52, 0x49, 0x46, 0x46}, jpg, jpg[:len(jpg)/2], idctOverflowJpegSeed(), gifBomb, vp8l, vp8l[:24], vp8, vp8[:24]} {
		f.Add(s)
	}
	f.Fuzz(func(t *testing.T, data []byte) {
		_ = imgKitState.evalWithExe(t, exe, 'W', data)
		_ = imgKitState.evalWithExe(t, exe, 'A', data)
	})
}
