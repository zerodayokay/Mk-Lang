// Why: image.DecodePng takes untrusted PNG bytes and must never panic, hang,
// or violate its DecodeLimits.
// What: FuzzStdImage_DecodePng (listed in tools/gate/safety.go).
// How: runs a long-lived release-built Mk oracle over stdin/stdout framing
// ([4-byte LE length][bytes] -> 1-line verdict), seeded with a PNG of every
// form and edge cases. Each input goes in as it is and once more with its
// rows compressed and its checksums set; skips if LLVM is absent.

package std

import (
	"bufio"
	"bytes"
	"compress/zlib"
	"encoding/binary"
	"hash/crc32"
	goimg "image"
	"image/color"
	"image/png"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
)

const imageFuzzOracle = `import std.image

Word4(b: []u8): int {
    return int(b[0]) | (int(b[1]) << 8) | (int(b[2]) << 16) | (int(b[3]) << 24)
}

export Main(sys: &System): WriteError|ReadError|OutOfMemory!void {
    var inp := sys.Stdin()
    var out := sys.Stdout()
    var ar := try Arena.New(sys.heap)
    defer ar.Free()
    var lim := image.DefaultDecodeLimits
    lim.max_width = 256
    lim.max_height = 256
    lim.max_bytes = 262144
    var hdr: [4]u8 = [0; 4]
    for {
        got := try inp.ReadAll(mut hdr[..])
        if got < 4 {
            return
        }
        n := Word4(hdr[..])
        if n < 0 || n > 1048576 {
            try Print(mut out, "badlen\n")
            try out.Flush()
            return
        }
        buf := try ar.Slice[u8](n)
        _ = try inp.ReadAll(buf)
        _ = image.DecodePng(&ar, buf[..], lim) else e {
            match e {
                image.Invalid(why: _) { try Print(mut out, "invalid\n") }
                image.Unsupported { try Print(mut out, "unsupported\n") }
                image.TooLarge { try Print(mut out, "toolarge\n") }
                OutOfMemory { try Print(mut out, "oom\n") }
                _ { try Print(mut out, "other\n") }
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

type imgOracle struct {
	mu  sync.Mutex
	cmd *exec.Cmd
	in  io.WriteCloser
	out *bufio.Reader
	exe string
}

var imgFuzzOracle imgOracle

func (o *imgOracle) ensureExe(t testing.TB) string {
	t.Helper()
	if o.exe != "" {
		return o.exe
	}
	root, err := packageTempDir("mk-imgfuzz-*")
	if err != nil {
		t.Fatal(err)
	}
	stdDir := copyStd(t, root, nil)
	if err := os.WriteFile(filepath.Join(root, "main.mk"), []byte(imageFuzzOracle), 0o644); err != nil {
		t.Fatal(err)
	}
	t.Setenv("MK_CACHE", filepath.Join(root, "cache"))
	exePath := filepath.Join(root, "imgoracle.exe")
	out, status := mkCmd(t, root, stdDir, "build", "--release", "-o", exePath, "main.mk")
	if strings.Contains(out, "no usable LLVM") {
		t.Skipf("needs the LLVM toolchain: %s", out)
	}
	if status != 0 {
		t.Fatalf("build image fuzz oracle (exit %d):\n%s", status, out)
	}
	o.exe = exePath
	return o.exe
}

func (o *imgOracle) check(t testing.TB, data []byte) {
	t.Helper()
	switch got := o.verdict(t, data); got {
	case "ok", "invalid", "unsupported", "toolarge", "oom":
	default:
		t.Fatalf("unexpected oracle verdict %q", got)
	}
}

// verdict is the word that the oracle prints for data.
func (o *imgOracle) verdict(t testing.TB, data []byte) string {
	t.Helper()
	if len(data) > 1048576 {
		data = data[:1048576]
	}
	o.mu.Lock()
	defer o.mu.Unlock()
	if o.cmd == nil {
		exe := o.ensureExe(t)
		cmd := exec.Command(exe)
		in, err := cmd.StdinPipe()
		if err != nil {
			t.Fatal(err)
		}
		out, err := cmd.StdoutPipe()
		if err != nil {
			t.Fatal(err)
		}
		if err := cmd.Start(); err != nil {
			t.Fatal(err)
		}
		o.cmd = cmd
		o.in = in
		o.out = bufio.NewReader(out)
	}
	var hdr [4]byte
	binary.LittleEndian.PutUint32(hdr[:], uint32(len(data)))
	if _, err := o.in.Write(hdr[:]); err != nil {
		o.reset()
		t.Fatalf("write len: %v", err)
	}
	if _, err := o.in.Write(data); err != nil {
		o.reset()
		t.Fatalf("write data: %v", err)
	}
	line, err := o.out.ReadString('\n')
	if err != nil {
		o.reset()
		t.Fatalf("oracle crashed or exited (%v) on %d bytes", err, len(data))
	}
	return strings.TrimSpace(line)
}

func (o *imgOracle) reset() {
	if o.in != nil {
		_ = o.in.Close()
	}
	if o.cmd != nil {
		_ = o.cmd.Process.Kill()
		_ = o.cmd.Wait()
	}
	o.cmd = nil
	o.in = nil
	o.out = nil
}

func seedPng(t testing.TB, rgba bool) []byte {
	t.Helper()
	var img goimg.Image
	if rgba {
		m := goimg.NewNRGBA(goimg.Rect(0, 0, 4, 3))
		m.SetNRGBA(1, 1, color.NRGBA{R: 10, G: 20, B: 30, A: 200})
		img = m
	} else {
		m := goimg.NewGray(goimg.Rect(0, 0, 3, 2))
		m.SetGray(0, 0, color.Gray{Y: 77})
		img = m
	}
	var buf bytes.Buffer
	if err := png.Encode(&buf, img); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

// pngSignature starts every PNG.
const pngSignature = "\x89PNG\r\n\x1a\n"

// openPng is a 5 by 3 PNG of one form whose IDAT holds the filtered rows as
// they are, not compressed, and whose checksums are 0. sealPng makes a file
// of it. In between, a changed byte reaches the decoder's rows, palette and
// header instead of failing at a checksum.
func openPng(depth, colorType, interlace byte) []byte {
	const width, height = 5, 3
	channels := map[byte]int{0: 1, 2: 3, 3: 1, 4: 2, 6: 4}[colorType]
	var rows []byte
	addRows := func(w, h int) {
		if w == 0 {
			return
		}
		for y := 0; y < h; y++ {
			rows = append(rows, byte((len(rows)+y)%5)) // filters of every kind
			for i := 0; i < (w*channels*int(depth)+7)/8; i++ {
				rows = append(rows, byte(len(rows)*37))
			}
		}
	}
	if interlace == 0 {
		addRows(width, height)
	} else {
		for _, p := range [7][4]int{{0, 0, 8, 8}, {4, 0, 8, 8}, {0, 4, 4, 8}, {2, 0, 4, 4}, {0, 2, 2, 4}, {1, 0, 2, 2}, {0, 1, 1, 2}} {
			addRows((width-p[0]+p[2]-1)/p[2], (height-p[1]+p[3]-1)/p[3])
		}
	}
	out := []byte(pngSignature)
	chunk := func(kind string, data []byte) {
		out = binary.BigEndian.AppendUint32(out, uint32(len(data)))
		out = append(append(out, kind...), data...)
		out = append(out, 0, 0, 0, 0)
	}
	chunk("IHDR", []byte{0, 0, 0, width, 0, 0, 0, height, depth, colorType, 0, 0, interlace})
	switch colorType {
	case 0:
		chunk("tRNS", []byte{0, 1})
	case 2:
		chunk("tRNS", []byte{0, 1, 0, 2, 0, 3})
	case 3:
		colors := make([]byte, 3<<depth)
		for i := range colors {
			colors[i] = byte(i * 11)
		}
		chunk("PLTE", colors)
		chunk("tRNS", []byte{0, 128})
	}
	chunk("IDAT", rows)
	chunk("IEND", nil)
	return out
}

// sealPng compresses what every IDAT holds and sets every checksum. Bytes
// that are not chunks stay as they are.
func sealPng(open []byte) []byte {
	if len(open) < len(pngSignature) {
		return open
	}
	out := append([]byte(nil), open[:len(pngSignature)]...)
	rest := open[len(pngSignature):]
	for len(rest) >= 12 {
		size := binary.BigEndian.Uint32(rest)
		if uint64(size) > uint64(len(rest)-12) {
			break
		}
		kind, data := rest[4:8], rest[8:8+size]
		if string(kind) == "IDAT" {
			var packed bytes.Buffer
			w := zlib.NewWriter(&packed)
			_, _ = w.Write(data)
			_ = w.Close()
			data = packed.Bytes()
		}
		out = binary.BigEndian.AppendUint32(out, uint32(len(data)))
		start := len(out)
		out = append(append(out, kind...), data...)
		out = binary.BigEndian.AppendUint32(out, crc32.ChecksumIEEE(out[start:]))
		rest = rest[12+size:]
	}
	return append(out, rest...)
}

// pngForms has the open form of each depth, color type and interlace method
// that the format allows.
func pngForms() [][]byte {
	var forms [][]byte
	for _, f := range []struct {
		colorType byte
		depths    []byte
	}{{0, []byte{1, 2, 4, 8, 16}}, {2, []byte{8, 16}}, {3, []byte{1, 2, 4, 8}}, {4, []byte{8, 16}}, {6, []byte{8, 16}}} {
		for _, depth := range f.depths {
			forms = append(forms, openPng(depth, f.colorType, 0), openPng(depth, f.colorType, 1))
		}
	}
	return forms
}

// TestStdImage_FuzzSeedsDecode checks that the seeds are files which both Go
// and DecodePng read, so that the fuzz target starts behind the checksums.
func TestStdImage_FuzzSeedsDecode(t *testing.T) {
	defer imgFuzzOracle.reset()
	for _, form := range pngForms() {
		file := sealPng(form)
		if _, err := png.Decode(bytes.NewReader(file)); err != nil {
			t.Fatalf("Go refuses the seed with header % x: %v", form[16:29], err)
		}
		if got := imgFuzzOracle.verdict(t, file); got != "ok" {
			t.Fatalf("DecodePng says %q to the seed with header % x", got, form[16:29])
		}
	}
}

// FuzzStdImage_DecodePng checks DecodePng never panics or hangs on arbitrary
// bytes, nor on the same bytes with their checksums set and rows compressed.
func FuzzStdImage_DecodePng(f *testing.F) {
	// Go ends a fuzz process that spends a minute on one input, and on a busy
	// machine the build of the oracle takes longer, so it comes first.
	imgFuzzOracle.ensureExe(f)
	f.Add([]byte{})
	f.Add([]byte{137, 80, 78, 71, 13, 10, 26, 10})
	f.Add(seedPng(f, false))
	f.Add(seedPng(f, true))
	for _, form := range pngForms() {
		f.Add(form)
	}
	f.Fuzz(func(t *testing.T, data []byte) {
		imgFuzzOracle.check(t, data)
		imgFuzzOracle.check(t, sealPng(data))
	})
}
