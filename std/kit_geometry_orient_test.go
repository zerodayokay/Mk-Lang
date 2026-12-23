// Why: a predicate that is right on random points can still be wrong exactly
// where a caller needs it, a rounding error away from zero.
//
// What: TestGeometryOrient compares Orient2, Orient3 and InCircle of
// kits/geometry with integer arithmetic. This file holds the driver, the
// families of points and the exact signs.
//
// How: every finite f64 is an integer in units of the smallest exponent of its
// row, so math/big.Int holds the determinant of the coordinate differences
// without rounding. The same points go through the plain f64 determinant, which
// has to fail on the nearly degenerate families, or they would test nothing.

package std

import (
	"encoding/binary"
	"math"
	"math/big"
	"math/rand/v2"
	"sync"
	"testing"
)

const orientDriver = `import geometry
import std.binary

Real(input: mut binary.Cursor): f64 {
    return f64.FromBits(input.U64().Must())
}

Pair(input: mut binary.Cursor): geometry.Vec2 {
    x := Real(input)
    return geometry.V2(x, Real(input))
}

Triple(input: mut binary.Cursor): geometry.Vec3 {
    x := Real(input)
    y := Real(input)
    return geometry.V3(x, y, Real(input))
}

Judge(mode: str, input: mut binary.Cursor): ?geometry.Sign {
    if mode == "Orient3" {
        a := Triple(input)
        b := Triple(input)
        c := Triple(input)
        return geometry.Orient3(a, b, c, Triple(input))
    }
    a := Pair(input)
    b := Pair(input)
    c := Pair(input)
    if mode == "Orient2" {
        return geometry.Orient2(a, b, c)
    }
    return geometry.InCircle(a, b, c, Pair(input))
}

// A multiple of every row size, so no row is split between two reads.
const Chunk: int = 48 * 64 * 1024

export Main(sys: &System): ReadError|WriteError|OutOfMemory!void {
    var stdin := sys.Stdin()
    var stdout := sys.Stdout()
    data := try sys.arena.Slice[u8](Chunk)
    signs := try sys.arena.Slice[u8](Chunk)
    for {
        n := try stdin.ReadAll(data)
        if n == 0 {
            return
        }
        var input := binary.Cursor.New(data[..n], binary.Little)
        var rows := 0
        for input.Remaining() > 0 {
            signs[rows] = if sign := Judge(sys.args[1], mut input) {
                match sign {
                    .Negative { b'-' }
                    .Zero { b'0' }
                    .Positive { b'+' }
                }
            } else {
                b'?'
            }
            rows += 1
        }
        try stdout.Bytes(signs[..rows])
    }
}
`

// orientPredicate is one predicate with its two determinants.
type orientPredicate struct {
	name        string
	points, dim int
	rows        int
	exact       func(p [][]*big.Int) int
	naive       func(p [][]float64) float64
}

var orientPredicates = []orientPredicate{
	{"Orient2", 3, 2, 1_400_000, func(p [][]*big.Int) int {
		u, v := orientSub(p[1], p[0]), orientSub(p[2], p[0])
		return orientMinor(u, v, 0, 1).Sign()
	}, func(p [][]float64) float64 {
		a, b, c := p[0], p[1], p[2]
		return float64((a[0]-c[0])*(b[1]-c[1])) - float64((a[1]-c[1])*(b[0]-c[0]))
	}},
	{"Orient3", 4, 3, 700_000, func(p [][]*big.Int) int {
		u, v, w := orientSub(p[1], p[0]), orientSub(p[2], p[0]), orientSub(p[3], p[0])
		return orientDot(w, []*big.Int{orientMinor(u, v, 1, 2), orientMinor(u, v, 2, 0), orientMinor(u, v, 0, 1)}).Sign()
	}, func(p [][]float64) float64 {
		var d [3][3]float64
		for i := range 3 {
			for k := range 3 {
				d[i][k] = p[i+1][k] - p[0][k]
			}
		}
		det := 0.0
		for k := range 3 {
			i, j := (k+1)%3, (k+2)%3
			det += float64(d[2][k] * (float64(d[0][i]*d[1][j]) - float64(d[0][j]*d[1][i])))
		}
		return det
	}},
	{"InCircle", 4, 2, 700_000, func(p [][]*big.Int) int {
		a, b, c := orientSub(p[0], p[3]), orientSub(p[1], p[3]), orientSub(p[2], p[3])
		return orientDot([]*big.Int{orientDot(a, a), orientDot(b, b), orientDot(c, c)},
			[]*big.Int{orientMinor(b, c, 0, 1), orientMinor(c, a, 0, 1), orientMinor(a, b, 0, 1)}).Sign()
	}, func(p [][]float64) float64 {
		var d [3][2]float64
		for i := range 3 {
			d[i] = [2]float64{p[i][0] - p[3][0], p[i][1] - p[3][1]}
		}
		det := 0.0
		for i := range 3 {
			b, c := d[(i+1)%3], d[(i+2)%3]
			square := float64(d[i][0]*d[i][0]) + float64(d[i][1]*d[i][1])
			det += float64(square * (float64(b[0]*c[1]) - float64(b[1]*c[0])))
		}
		return det
	}},
}

func orientSub(a, b []*big.Int) []*big.Int {
	out := make([]*big.Int, len(a))
	for i := range a {
		out[i] = new(big.Int).Sub(a[i], b[i])
	}
	return out
}

func orientDot(a, b []*big.Int) *big.Int {
	sum, product := new(big.Int), new(big.Int)
	for i := range a {
		sum.Add(sum, product.Mul(a[i], b[i]))
	}
	return sum
}

func orientMinor(u, v []*big.Int, i, j int) *big.Int {
	left := new(big.Int).Mul(u[i], v[j])
	return left.Sub(left, new(big.Int).Mul(u[j], v[i]))
}

// orientIntegers scales all coordinates by one power of two that makes them
// integers. That keeps the sign of every determinant.
func orientIntegers(p [][]float64) [][]*big.Int {
	least := math.MaxInt
	for _, point := range p {
		for _, x := range point {
			if _, exp := math.Frexp(x); x != 0 {
				least = min(least, exp)
			}
		}
	}
	out := make([][]*big.Int, len(p))
	for i, point := range p {
		out[i] = make([]*big.Int, len(point))
		for k, x := range point {
			fraction, exp := math.Frexp(x)
			whole := big.NewInt(int64(math.Ldexp(fraction, 53)))
			if x != 0 {
				whole.Lsh(whole, uint(exp-least))
			}
			out[i][k] = whole
		}
	}
	return out
}

// Exponents at which a product of two, three or four coordinates starts to
// underflow or overflow, or a coordinate itself is near an end of the range.
var orientExponents = []int{-1074, -1060, -1022, -969, -540, -537, -511, -485, -358, -340, -268, -255, 0, 255, 341, 511, 640, 995, 1010, 1020}

// orientFamilies names what orientRow draws. The nearly degenerate families
// come first.
var orientFamilies = []string{"rounded", "nudged", "scaled", "axes", "cluster", "grid", "far", "random", "shared", "extreme"}

const orientNear = 6

// orientFlat returns points of a row that lie on one line, plane or circle up
// to the rounding of their coordinates.
func orientFlat(rng *rand.Rand, q *orientPredicate) [][]float64 {
	some := func() float64 { return 2*rng.Float64() - 1 }
	p := make([][]float64, q.points)
	if q.name == "InCircle" {
		x, y, r := some(), some(), rng.Float64()
		for i := range p {
			sin, cos := math.Sincos(2 * math.Pi * rng.Float64())
			p[i] = []float64{x + r*cos, y + r*sin}
		}
		return p
	}
	var base, u, v [3]float64
	for k := range q.dim {
		base[k], u[k] = some(), some()
		if q.dim == 3 {
			v[k] = some()
		}
	}
	for i := range p {
		s, t := some(), some()
		p[i] = make([]float64, q.dim)
		for k := range p[i] {
			p[i][k] = base[k] + s*u[k] + t*v[k]
		}
	}
	return p
}

func orientRow(rng *rand.Rand, q *orientPredicate, family string) [][]float64 {
	exponent := func() int { return orientExponents[rng.IntN(len(orientExponents))] + rng.IntN(7) - 3 }
	p := orientFlat(rng, q)
	each := func(change func(i, k int, x float64) float64) {
		for i := range p {
			for k, x := range p[i] {
				p[i][k] = change(i, k, x)
			}
		}
	}
	whole := func(int, int, float64) float64 { return float64(rng.IntN(9) - 4) }
	switch family {
	case "nudged": // a few units in the last place off
		each(func(_, _ int, x float64) float64 {
			return math.Float64frombits(math.Float64bits(x) + uint64(rng.IntN(5)) - 2)
		})
	case "far": // an offset leaves few bits for the shape
		size := math.Ldexp(1, 20+rng.IntN(34))
		each(func(_, _ int, x float64) float64 { return x + size })
	case "scaled":
		exp := exponent()
		each(func(_, _ int, x float64) float64 { return math.Ldexp(x, exp) })
	case "axes": // a scale of its own along each axis, which keeps lines and planes
		exps := []int{exponent(), exponent(), exponent()}
		if q.name == "InCircle" {
			exps[1] = exps[0]
		}
		each(func(_, k int, x float64) float64 { return math.Ldexp(x, exps[k]) })
	case "cluster": // all points but one close together and nearly on a line
		small, large := exponent(), exponent()
		u := orientFlat(rng, &orientPredicates[q.dim-2])
		far, near := rng.IntN(len(p)), rng.IntN(len(p))
		each(func(i, k int, x float64) float64 {
			switch i {
			case far:
				return math.Ldexp(x, large)
			case near:
				return 0
			}
			return math.Ldexp(float64(rng.IntN(5)-2)*u[0][k], small)
		})
	case "grid": // small integers, often degenerate, at any scale
		exp := exponent()
		each(whole)
		each(func(_, _ int, x float64) float64 { return math.Ldexp(x, exp) })
	case "random":
		each(func(int, int, float64) float64 { return 2*rng.Float64() - 1 })
	case "shared": // some coordinates and points occur twice
		each(func(i, k int, x float64) float64 { return p[rng.IntN(i+1)][k] })
		if rng.IntN(4) == 0 {
			copy(p[rng.IntN(len(p))], p[rng.IntN(len(p))])
		}
	case "extreme": // any finite encoding, zeros of both signs and the ends
		ends := []float64{0, math.Copysign(0, -1), math.MaxFloat64, -math.MaxFloat64, 0x1p-1074, -0x1p-1074, 0x1p-1022, 1}
		each(func(int, int, float64) float64 {
			if rng.IntN(3) == 0 {
				return ends[rng.IntN(len(ends))]
			}
			for {
				if x := math.Float64frombits(rng.Uint64()); !math.IsNaN(x) && !math.IsInf(x, 0) {
					return x
				}
			}
		})
	}
	each(func(_, _ int, x float64) float64 { return max(-math.MaxFloat64, min(math.MaxFloat64, x)) })
	return p
}

func orientSign(det float64) byte {
	switch {
	case det > 0:
		return '+'
	case det < 0:
		return '-'
	case det == 0:
		return '0'
	}
	return '?'
}

// orientBatch is what one worker drew.
type orientBatch struct {
	input  []byte
	want   []byte
	missed [16]int // rows by family that the plain determinant gets wrong
	zeros  [16]int
}

func (b *orientBatch) add(p [][]float64, want byte) {
	for _, point := range p {
		for _, x := range point {
			b.input = binary.LittleEndian.AppendUint64(b.input, math.Float64bits(x))
		}
	}
	b.want = append(b.want, want)
}

func TestGeometryOrient(t *testing.T) {
	builds := buildGeometryDriver(t, orientDriver)
	for i := range orientPredicates {
		q := &orientPredicates[i]
		t.Run(q.name, func(t *testing.T) { checkOrient(t, builds, q) })
	}
}

func checkOrient(t *testing.T, builds []string, q *orientPredicate) {
	const workers = 4
	var batches [workers]orientBatch
	var wait sync.WaitGroup
	for w := range batches {
		wait.Go(func() {
			rng := rand.New(rand.NewPCG(uint64(w), uint64(q.points*q.dim)))
			b := &batches[w]
			for i := range q.rows / workers {
				f := i % len(orientFamilies)
				p := orientRow(rng, q, orientFamilies[f])
				want := orientSign(float64(q.exact(orientIntegers(p))))
				b.add(p, want)
				if want == '0' {
					b.zeros[f]++
				}
				if orientSign(q.naive(p)) != want {
					b.missed[f]++
				}
			}
			for i := range 300 { // one coordinate that is not finite
				p := orientRow(rng, q, orientFamilies[i%len(orientFamilies)])
				p[rng.IntN(q.points)][rng.IntN(q.dim)] = []float64{math.NaN(), math.Inf(1), math.Inf(-1)}[i%3]
				b.add(p, '?')
			}
		})
	}
	wait.Wait()
	for w := range batches {
		b := &batches[w]
		for _, exe := range builds {
			run := runNative(t, exe, string(b.input), q.name)
			if run.code != 0 || len(run.stdout) != len(b.want) {
				t.Fatalf("%s exited %d with %d signs for %d rows\n%s", exe, run.code, len(run.stdout), len(b.want), run.stderr)
			}
			for i, want := range b.want {
				if got := run.stdout[i]; got != want {
					row := b.input[len(b.input)/len(b.want)*i:][:8*q.points*q.dim]
					t.Fatalf("%s: row %d (%s) gives %c, want %c\n%x", exe, i, orientFamilies[i%len(orientFamilies)], got, want, orientFloats(row))
				}
			}
		}
	}
	each := q.rows / len(orientFamilies)
	for f, name := range orientFamilies {
		missed, zeros := 0, 0
		for w := range batches {
			missed, zeros = missed+batches[w].missed[f], zeros+batches[w].zeros[f]
		}
		t.Logf("%-8s %d rows, %d exactly zero, plain f64 wrong on %d", name, each, zeros, missed)
		if f < orientNear && missed < each/50 {
			t.Errorf("the plain determinant fails on %d of %d %s rows: they are not close enough to degenerate", missed, each, name)
		}
	}
}

func orientFloats(row []byte) []float64 {
	var out []float64
	for ; len(row) > 0; row = row[8:] {
		out = append(out, math.Float64frombits(binary.LittleEndian.Uint64(row)))
	}
	return out
}
