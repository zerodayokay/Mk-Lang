// Why: round trips alone miss a byte permutation shared by both directions.
// What: TestUUIDDifferential compares both text parsers, the byte conversion,
// WriteText and Format with Go's hexadecimal codec in dev and release.
// How: fixed-width requests carry arbitrary bytes, including ASCII controls.
// Each successful response includes all 16 raw bytes and both text spellings.

package std

import (
	"encoding/hex"
	"fmt"
	"math/rand/v2"
	"strings"
	"testing"
)

const uuidProgram = `import std.uuid

Read(kind: u8, b: []u8): uuid.BadLength|uuid.BadSeparator|uuid.BadDigit!uuid.Uuid {
    if kind == b'b' {
        var octets: [16]u8 = Zero()
        (mut octets[..]).CopyFrom(b)
        return uuid.FromBytes(octets)
    }
    s := str.From(b).Must()
    if kind == b'c' {
        return try uuid.ParseCompact(s)
    }
    return try uuid.Parse(s)
}

export Main(sys: &System): ReadError|WriteError!void {
    var inp := sys.Stdin()
    var out := sys.Stdout()
    var request: [40]u8 = Zero()
    for {
        n := try inp.ReadAll(mut request)
        if n == 0 {
            break
        }
        Assert(n == request.Len())
        id := Read(request[0], request[2..2 + int(request[1])]) else e {
            match e {
                uuid.BadLength(want, got) { try Print(mut out, "length {want} {got}\n", (want, got)) }
                uuid.BadSeparator(offset) { try Print(mut out, "separator {offset}\n", (offset)) }
                uuid.BadDigit(offset) { try Print(mut out, "digit {offset}\n", (offset)) }
            }
            continue
        }
        var buf: [uuid.TextLen]u8 = Zero()
        text := id.WriteText(mut buf).Must()
        bytes := id.Bytes()
        try out.Bytes(&bytes)
        try Print(mut out, "{id} {text}\n", (id, text))
    }
    try out.Flush()
}
`

func uuidGrouped(b []byte) string {
	return fmt.Sprintf("%x-%x-%x-%x-%x", b[:4], b[4:6], b[6:8], b[8:10], b[10:])
}

func uuidAnswer(b []byte) string {
	s := uuidGrouped(b)
	return string(b) + s + " " + s + "\n"
}

func TestUUIDDifferential(t *testing.T) {
	var input strings.Builder
	var responses []string
	add := func(kind byte, data, answer string) {
		var request [40]byte
		request[0], request[1] = kind, byte(len(data))
		if copy(request[2:], data) != len(data) {
			t.Fatal("test request too long")
		}
		input.Write(request[:])
		responses = append(responses, answer)
	}
	rng := rand.New(rand.NewPCG(42, 17))
	for i := range 512 {
		var b [16]byte
		for j := range b {
			if i < 256 {
				b[j] = byte(i) // Exercise every octet at every position.
			} else {
				b[j] = byte(rng.Uint32())
			}
		}
		want := uuidAnswer(b[:])
		add('b', string(b[:]), want)
		add('g', strings.ToUpper(uuidGrouped(b[:])), want)
		add('c', hex.EncodeToString(b[:]), want)
	}
	for _, kind := range []byte{'g', 'c'} {
		base := "7c9e6679-7425-40de-944b-e07fc1f90ae7"
		if kind == 'c' {
			base = strings.ReplaceAll(base, "-", "")
		}
		for n := range 39 {
			if n != len(base) {
				add(kind, (base + "      ")[:n], fmt.Sprintf("length %d %d\n", len(base), n))
			}
		}
		for i := range len(base) {
			for ch := range 128 {
				s := base[:i] + string(byte(ch)) + base[i+1:]
				if base[i] == '-' && ch != '-' {
					add(kind, s, fmt.Sprintf("separator %d\n", i))
					continue
				}
				raw, err := hex.DecodeString(strings.ReplaceAll(s, "-", ""))
				if err != nil {
					add(kind, s, fmt.Sprintf("digit %d\n", i))
					continue
				}
				add(kind, s, uuidAnswer(raw))
			}
		}
		for _, u := range []string{"é", "９", "🧭"} {
			i := len(base) - len(u)
			add(kind, base[:i]+u, fmt.Sprintf("digit %d\n", i))
		}
	}
	for _, flags := range [][]string{nil, {"--release"}} {
		exe := buildNative(t, nil, uuidProgram, flags...)
		got := runNative(t, exe, input.String())
		if got.code != 0 {
			t.Fatalf("%v exit %d: %s", flags, got.code, got.stderr)
		}
		rest := got.stdout
		for i, want := range responses {
			if !strings.HasPrefix(rest, want) {
				request := input.String()[i*40 : (i+1)*40]
				t.Fatalf("%v request %d %q: got %q, want %q", flags, i, request, rest[:min(len(rest), len(want))], want)
			}
			rest = rest[len(want):]
		}
		if rest != "" {
			t.Fatalf("%v unexpected trailing output (%d bytes)", flags, len(rest))
		}
		t.Logf("%v checked %d UUID responses", flags, len(responses))
	}
}
