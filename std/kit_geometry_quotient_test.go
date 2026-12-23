// Why: rounding a quotient twice is wrong for one fraction in some thousands,
// which no example by hand is likely to hit.
//
// What: TestGeometryQuotient compares Quotient of kits/geometry with the
// rounding of math/big.
//
// How: numerators and denominators of up to 256 bits, many built so that the
// quotient is a tie of f64 or a step beside one, at exponents over the whole
// range and beyond its ends.

package std

import (
	"encoding/binary"
	"math"
	"math/big"
	"math/rand/v2"
	"testing"
)

// The numbers of a row: two times a sign and four words, and an exponent.
const quotientRow = 11

const quotientDriver = `import geometry
import std.big
import std.binary

Whole(input: mut binary.Cursor, words: mut []u64): big.Int from words {
    is_negative := input.U64().Must() != 0
    var n := 0
    for i in 0..words.Len() {
        words[i] = input.U64().Must()
        n = if words[i] != 0 { i + 1 } else { n }
    }
    return big.FromWords(words[..n], is_negative)
}

export Main(sys: &System): ReadError|WriteError|OutOfMemory!void {
    var stdin := sys.Stdin()
    var stdout := sys.Stdout()
    data := try sys.arena.Slice[u8](1 << 24)
    size := try stdin.ReadAll(data)
    var input := binary.Cursor.New(data[..size], binary.Little)
    space := try sys.arena.Slice[u8](1 << 21)
    var out := binary.Writer.New(space, binary.Little)
    [over, under] := [try sys.arena.Slice[u64](4), try sys.arena.Slice[u64](4)]
    for input.Remaining() > 0 {
        n := Whole(mut input, over)
        d := Whole(mut input, under)
        exp := Cast[int](input.I64().Must())
        x := try geometry.Quotient(sys.arena, &n, &d, exp)
        out.PutU64(x.Bits()).Must()
    }
    written := out.Position()
    try stdout.Bytes(space[..written])
}
`

func quotientWhole(rng *rand.Rand, bits int) *big.Int {
	x := new(big.Int)
	for range 4 {
		x.Lsh(x, 64).Or(x, new(big.Int).SetUint64(rng.Uint64()))
	}
	return x.Rsh(x, uint(256-1-rng.IntN(bits)))
}

// quotientCase returns n, d and an exponent.
func quotientCase(rng *rand.Rand, kind int) (n, d *big.Int, exp int) {
	d = quotientWhole(rng, 180)
	if d.Sign() == 0 {
		d.SetInt64(3)
	}
	switch kind {
	case 0: // any fraction
		n = quotientWhole(rng, 250)
	default: // halfway between two f64 times d, and a step of one beside it
		n = new(big.Int).SetUint64(rng.Uint64()>>uint(10+rng.IntN(3)) | 1)
		n.Mul(n, d)
		if kind == 2 {
			n.Add(n, big.NewInt(int64(rng.IntN(3)-1)))
		}
	}
	top := []int{0, -1022, -1074, 1023, -1050, 40, 1020, -1076}[rng.IntN(8)] + rng.IntN(5) - 2
	return n, d, top - (n.BitLen() - d.BitLen())
}

func TestGeometryQuotient(t *testing.T) {
	builds := buildGeometryDriver(t, quotientDriver)
	rng := rand.New(rand.NewPCG(0x9007, 0x1e17))
	const rows = 150_000
	var input []byte
	var want []float64
	twice := 0
	for i := range rows {
		n, d, exp := quotientCase(rng, i%3)
		signs := [2]uint64{rng.Uint64() & 1, rng.Uint64() & 1}
		for k, x := range []*big.Int{n, d} {
			input = binary.LittleEndian.AppendUint64(input, signs[k])
			var bytes [32]byte
			x.FillBytes(bytes[:])
			for w := range 4 {
				input = binary.LittleEndian.AppendUint64(input, binary.BigEndian.Uint64(bytes[24-8*w:]))
			}
		}
		input = binary.LittleEndian.AppendUint64(input, uint64(int64(exp)))
		q := new(big.Rat).SetFrac(n, d)
		power := new(big.Int).Lsh(big.NewInt(1), uint(max(exp, -exp)))
		if exp < 0 {
			q.Quo(q, new(big.Rat).SetInt(power))
		} else {
			q.Mul(q, new(big.Rat).SetInt(power))
		}
		x, _ := q.Float64()
		// The parts rounded first, or the quotient rounded before it is scaled.
		first, _ := new(big.Rat).SetFrac(n, d).Float64()
		if math.Ldexp(first, exp) != x {
			twice++
		}
		if signs[0] != signs[1] && x != 0 {
			x = -x
		}
		want = append(want, x)
	}
	var outputs []string
	for _, exe := range builds {
		run := runNative(t, exe, string(input))
		if run.code != 0 || len(run.stdout) != 8*rows {
			t.Fatalf("%s exited %d with %d bytes\n%s", exe, run.code, len(run.stdout), run.stderr)
		}
		outputs = append(outputs, run.stdout)
	}
	for i, x := range want {
		for _, out := range outputs {
			got := binary.LittleEndian.Uint64([]byte(out[8*i:][:8]))
			if got != math.Float64bits(x) {
				t.Fatalf("row %d is %x, want %x\n%x", i, got, math.Float64bits(x), input[8*quotientRow*i:][:8*quotientRow])
			}
		}
	}
	if twice < rows/1000 {
		t.Errorf("rounding twice is wrong on only %d of %d rows", twice, rows)
	}
	t.Logf("%d quotients, rounding twice is wrong on %d", rows, twice)
}
