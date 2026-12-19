// Why: symmetric load and store mistakes can survive integer round trips.
// What: TestBinaryDifferential, TestBinaryBlocks and TestBinaryReference.
// How: generate a Mk caller with Go encoding/binary wire bytes. Test direct
// and sequential operations at each alignment and cut, then compare the
// exported declarations to the library surface.

package std

import (
	"encoding/binary"
	"fmt"
	"math/rand/v2"
	"slices"
	"strconv"
	"strings"
	"testing"
)

// Go supplies the field value and its wire representation independently
// of the code being tested. Substitute the operation name and type for
// each of Mk's signed and unsigned widths.
const binaryField = `
ProbeU16(order: binary.Order, x: u16, field: []u8) {
    n := field.Len()
    for at in 0..16 {
        var input: [32]u8 = [0xA5; 32]
        for i, b in field {
            input[at + i] = b
        }
        for left in 0..n {
            end := at + left
            var failed := 0
            _ = order.U16(input[..end], at) else e {
                Expect(e, at, n, left)
                failed += 1
                0
            }
            var cur := binary.Cursor.New(input[..end], order)
            _ = cur.Take(at).Must()
            _ = cur.U16() else e {
                Expect(e, at, n, left)
                failed += 1
                0
            }
            Assert(cur.Position() == at && cur.Remaining() == left)

            var direct: [32]u8 = [0xA5; 32]
            order.PutU16(mut direct[..end], at, x) else e {
                Expect(e, at, n, left)
                failed += 1
            }
            var seq: [32]u8 = [0xA5; 32]
            var w := binary.Writer.New(mut seq[..end], order)
            w.Bytes(input[..at]).Must()
            w.PutU16(x) else e {
                Expect(e, at, n, left)
                failed += 1
            }
            Assert(failed == 4)
            Assert(w.Position() == at && w.Remaining() == left)
            for i in 0..32 {
                Assert(direct[i] == 0xA5 && seq[i] == 0xA5)
            }
        }

        for extra in [0, 3] {
            end := at + n + extra
            Assert(order.U16(input[..end], at).Must() == x)
            var cur := binary.Cursor.New(input[..end], order)
            _ = cur.Take(at).Must()
            Assert(cur.U16().Must() == x)
            Assert(cur.Position() == at + n && cur.Remaining() == extra)

            var direct: [32]u8 = [0xA5; 32]
            order.PutU16(mut direct[..end], at, x).Must()
            var seq: [32]u8 = [0xA5; 32]
            var w := binary.Writer.New(mut seq[..end], order)
            w.Bytes(input[..at]).Must()
            w.PutU16(x).Must()
            Assert(w.Position() == at + n && w.Remaining() == extra)
            for i, b in input {
                Assert(direct[i] == b && seq[i] == b)
            }
        }
    }
}
`

const binaryPrelude = `import std.binary

Expect(e: binary.Bounds, at: int, n: int, left: int) {
    match e {
        binary.Bounds(offset, needed, remaining) {
            Assert(offset == at && needed == n && remaining == left)
        }
    }
}
`

func TestBinaryDifferential(t *testing.T) {
	var source, calls strings.Builder
	source.WriteString(binaryPrelude)
	rng := rand.New(rand.NewPCG(1, 2))
	cases := 0
	for _, bits := range []int{16, 32, 64} {
		top := uint64(1) << (bits - 1)
		mask := top | (top - 1)
		values := []uint64{0, 1, top - 1, top, top + 1, mask - 1, mask, 0x0123456789ABCDEF & mask}
		for range 8 {
			values = append(values, rng.Uint64()&mask)
		}
		for _, kind := range []string{"U", "I"} {
			method := kind + strconv.Itoa(bits)
			repl := strings.NewReplacer("U16", method, "u16", strings.ToLower(method))
			source.WriteString(repl.Replace(binaryField))
			for _, order := range []binary.ByteOrder{binary.LittleEndian, binary.BigEndian} {
				name := strings.TrimSuffix(order.String(), "Endian")
				for _, raw := range values {
					buf := make([]byte, bits/8)
					switch bits {
					case 16:
						order.PutUint16(buf, uint16(raw))
					case 32:
						order.PutUint32(buf, uint32(raw))
					case 64:
						order.PutUint64(buf, raw)
					}
					literal := strconv.FormatUint(raw, 10)
					if kind == "I" {
						// Sign-extend before spelling the decimal literal.
						literal = strconv.FormatInt(int64(raw<<(64-bits))>>(64-bits), 10)
					}
					fmt.Fprintf(&calls, "    Probe%s(binary.%s, %s, b\"", method, name, literal)
					for _, b := range buf {
						fmt.Fprintf(&calls, "\\x%02x", b)
					}
					calls.WriteString("\")\n")
					cases += 16 * (len(buf) + 2)
				}
			}
		}
	}
	fmt.Fprintf(&source, "\nexport Main(sys: &System): WriteError!void {\n%s    try sys.Print(\"done\\n\")\n}\n", calls.String())
	for _, mode := range []string{"dev", "release"} {
		t.Run(mode, func(t *testing.T) {
			var flags []string
			if mode == "release" {
				flags = []string{"--release"}
			}
			exe := buildNative(t, nil, source.String(), flags...)
			wantRun(t, runNative(t, exe, ""), 0, "done\n")
			t.Logf("%d value/order/offset/length cases, direct and sequential reads and writes", cases)
		})
	}
}

// TestBinaryBlocks runs the retry, view, boundary and compile-time cases
// in the regular std test pass.
func TestBinaryBlocks(t *testing.T) {
	root := t.TempDir()
	out, status := mkCmd(t, root, copyStd(t, root, nil), "test", "--strict", "--run", "binary ", "--std", "std.binary")
	if strings.Contains(out, "no usable LLVM") {
		t.Skipf("needs the LLVM toolchain: %s", out)
	}
	want := strings.Count(readText(t, "binary/tests_binary.mk"), "\ntest \"")
	if status != 0 || want == 0 || strings.Count(out, "PASS std.binary ") != want {
		t.Fatalf("expected all %d binary test blocks to pass (exit %d):\n%s", want, status, out)
	}
}

// The module map lists constants and types. The library surface gives
// every signature, including the loans held by the cursor and writer.
func TestBinaryReference(t *testing.T) {
	const mod = "std.binary"
	var want, got, names []string
	for _, item := range parseReferenceAPI(t) {
		if item.inSect == mod {
			if item.mod != mod {
				t.Errorf("%s routed to %s", item.text, item.mod)
			}
			want = append(want, strings.TrimSuffix(item.text, " {"))
		}
	}
	for _, d := range moduleDecls(t, mod) {
		if blockKind(d.text) {
			names = append(names, blockName(d.text))
			for _, field := range d.body {
				if strings.HasPrefix(field, "export ") {
					t.Errorf("unexpected public field %s in %s", field, d.text)
				}
			}
		}
		if strings.HasPrefix(d.text, "const ") || strings.HasPrefix(d.text, "error ") {
			_, name := itemHead(d.text)
			names = append(names, name)
		}
		if !strings.HasPrefix(d.text, "const ") {
			got = append(got, d.text)
		}
	}
	table := moduleTable(t)[mod]
	slices.Sort(table)
	slices.Sort(names)
	slices.Sort(want)
	slices.Sort(got)
	if len(table) == 0 || !slices.Equal(table, names) {
		t.Errorf("module map %v, declared %v", table, names)
	}
	if len(want) == 0 || !slices.Equal(want, got) {
		t.Errorf("reference:\n%s\nexports:\n%s", strings.Join(want, "\n"), strings.Join(got, "\n"))
	}
}
