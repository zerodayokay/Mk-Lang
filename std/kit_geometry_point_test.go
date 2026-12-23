// Why: a point of intersection that is wrong in its last place, or an answer
// about it that belongs to a neighbour, opens a mesh that was closed.
//
// What: TestGeometryPoints compares the exact points and planes of kits/geometry
// with fractions: where edges and planes meet, their nearest f64, on which side
// of planes such points lie, how they turn and their order.
//
// How: a row holds three triangles, two edges and one more point. Five points
// are made of them, and a plane through three of these. The families put all
// planes and edges through one place up to rounding, on a small grid or at the
// ends of the range. The same questions about the rounded points have to get
// wrong answers, or the rows are too easy.

package std

import (
	"encoding/binary"
	"math"
	"math/big"
	"math/rand/v2"
	"runtime"
	"sync"
	"testing"
)

const pointDriver = `import geometry
import std.binary

Real(input: mut binary.Cursor): f64 {
    return f64.FromBits(input.U64().Must())
}

Place(a: &Arena, input: mut binary.Cursor): OutOfMemory!geometry.Point from a {
    x := Real(input)
    y := Real(input)
    return (try geometry.Point.At(a, geometry.V3(x, y, Real(input)))).Must()
}

Byte(out: mut binary.Writer, letter: u8) {
    out.Bytes(&[letter]).Must()
}

Made(out: mut binary.Writer, point: &?geometry.Point) {
    p := *point else {
        Byte(out, b'n')
        return
    }
    Byte(out, b'p')
    at := p.Near()
    for x in [at.x, at.y, at.z] {
        out.PutU64(x.Bits()).Must()
    }
}

Letter(sign: geometry.Sign): u8 {
    return match sign {
        .Negative { b'-' }
        .Zero { b'0' }
        .Positive { b'+' }
    }
}

const Axes: [3]geometry.Axis = [geometry.Axis.X, geometry.Axis.Y, geometry.Axis.Z]

Judge(a: &Arena, input: mut binary.Cursor, out: mut binary.Writer, axis: geometry.Axis): OutOfMemory!void {
    c := [
        try Place(a, input), try Place(a, input), try Place(a, input),
        try Place(a, input), try Place(a, input), try Place(a, input),
        try Place(a, input), try Place(a, input), try Place(a, input),
        try Place(a, input), try Place(a, input), try Place(a, input),
    ]
    var planes: [4]?geometry.Plane = [
        try geometry.Plane.Through(a, &c[0], &c[1], &c[2]),
        try geometry.Plane.Through(a, &c[3], &c[4], &c[5]),
        try geometry.Plane.Through(a, &c[6], &c[7], &c[8]),
        none,
    ]
    var made: [5]?geometry.Point = [none; 5]
    if p := planes[0] {
        made[0] = try p.Cut(a, &c[9], &c[10])
        made[2] = try p.Cut(a, &c[10], &c[11])
    }
    if p := planes[1] {
        made[1] = try p.Cut(a, &c[9], &c[10])
    }
    if p := planes[0] {
        if q := planes[1] {
            if r := planes[2] {
                made[3] = try p.Meet(a, &q, &r)
            }
        }
    }
    if upright := try geometry.Plane.Along(a, axis, &c[9], &c[10]) {
        made[4] = try upright.Cut(a, &c[0], &c[1])
    }
    for i in 0..5 {
        Made(out, &made[i])
    }
    var points: [7]geometry.Point = [c[9]; 7]
    points[1] = c[10]
    for i in 0..5 {
        points[2 + i] = made[i] else { c[11] }
    }
    planes[3] = try geometry.Plane.Through(a, &points[2], &points[4], &points[5])
    for i in 0..4 {
        plane := planes[i] else {
            Byte(out, b'n')
            continue
        }
        for k in 0..7 {
            Byte(out, Letter(try plane.Side(a, &points[k])))
        }
    }
    for i in 0..7 {
        [p, q, r] := [&points[i], &points[(i + 1) % 7], &points[(i + 3) % 7]]
        for k in 0..3 {
            Byte(out, Letter(try Axes[k].Turn(a, p, q, r)))
            Byte(out, Letter(try p.Compare(a, q, Axes[k])))
            Byte(out, Letter(try p.Compare(a, r, Axes[k])))
        }
        Byte(out, if try p.IsAt(a, q) { b'=' } else { b'!' })
        Byte(out, if try p.IsAt(a, r) { b'=' } else { b'!' })
    }
}

export Main(sys: &System): ReadError|WriteError|OutOfMemory!void {
    var stdin := sys.Stdin()
    var stdout := sys.Stdout()
    data := try sys.arena.Slice[u8](1 << 25)
    size := try stdin.ReadAll(data)
    var input := binary.Cursor.New(data[..size], binary.Little)
    space := try sys.arena.Slice[u8](1 << 25)
    var out := binary.Writer.New(space, binary.Little)
    var scratch := try sys.arena.Sub()
    defer scratch.Free()
    var row := 0
    for input.Remaining() > 0 {
        mark := scratch.Mark()
        try Judge(&scratch, mut input, mut out, Axes[row % 3])
        scratch.Rewind(mark)
        row += 1
    }
    written := out.Position()
    try stdout.Bytes(space[..written])
}
`

const pointRow = 12 // points

var pointFamilies = [...]string{"random", "bundle", "distant", "grid", "tenths", "shared", "extreme"}

// pointFamily makes the last family rare: its fractions have tens of thousands of
// bits, which cost the reference a long time.
func pointFamily(row int) int {
	if row%100 == 99 {
		return len(pointFamilies) - 1
	}
	return row % (len(pointFamilies) - 1)
}

// Families whose places lie so close together that rounding confuses them.
func isPointBundle(family int) bool { return family == 1 || family == 2 }

func pointsOf(rng *rand.Rand, family int) (p [pointRow][3]float64) {
	some := func() [3]float64 {
		return [3]float64{2*rng.Float64() - 1, 2*rng.Float64() - 1, 2*rng.Float64() - 1}
	}
	for i := range p {
		p[i] = some()
	}
	switch pointFamilies[family] {
	case "bundle", "distant": // every plane and edge through one place up to rounding
		center := some()
		if family == 2 {
			for k := range center {
				center[k] *= math.Ldexp(1, 8+rng.IntN(20))
			}
		}
		for i := range p {
			for k := range 3 {
				switch {
				case i < 9 && i%3 == 2:
					p[i][k] = 3*center[k] - p[i-1][k] - p[i-2][k]
				case i == 10:
					p[i][k] = 2*center[k] - p[9][k]
				default:
					p[i][k] += center[k]
				}
			}
		}
	case "grid", "tenths":
		unit := []float64{1, 0.1}[family-3]
		for i := range p {
			for k := range 3 {
				p[i][k] = float64(rng.IntN(5)-2) * unit
			}
		}
	case "shared":
		for i := range p {
			p[i] = p[rng.IntN(i+1)]
		}
	case "extreme":
		for i := range p {
			for k := range 3 {
				p[i][k] = []float64{0, math.MaxFloat64, -math.MaxFloat64, 0x1p-1074, -0x1p-1074, 0x1p-1022, 1, math.Copysign(0, -1),
					math.Ldexp(p[i][k], rng.IntN(2000)-1000), p[i][k]}[rng.IntN(10)]
			}
		}
	}
	return p
}

type ratVec [3]*big.Rat

func ratSub(a, b ratVec) (d ratVec) {
	for k := range d {
		d[k] = new(big.Rat).Sub(a[k], b[k])
	}
	return d
}

func ratDot(a, b ratVec) *big.Rat {
	return geoSum(geoMul(a[0], b[0]), geoMul(a[1], b[1]), geoMul(a[2], b[2]))
}

func ratCross(a, b ratVec) (c ratVec) {
	for k := range c {
		i, j := (k+1)%3, (k+2)%3
		c[k] = new(big.Rat).Sub(geoMul(a[i], b[j]), geoMul(a[j], b[i]))
	}
	return c
}

// ratPlane is the plane through a place with a normal that is not zero.
type ratPlane struct{ normal, at ratVec }

func newRatPlane(normal, at ratVec) *ratPlane {
	if ratDot(normal, normal).Sign() == 0 {
		return nil
	}
	return &ratPlane{normal, at}
}

func ratThrough(p, q, r ratVec) *ratPlane {
	return newRatPlane(ratCross(ratSub(q, p), ratSub(r, p)), p)
}

func (p *ratPlane) height(at ratVec) *big.Rat { return ratDot(p.normal, ratSub(at, p.at)) }

// cut walks from a along the edge by the share that reaches the plane.
func (p *ratPlane) cut(a, b ratVec) *ratVec {
	way := ratSub(b, a)
	slope := ratDot(p.normal, way)
	if slope.Sign() == 0 {
		return nil
	}
	share := new(big.Rat).Quo(p.height(a), slope)
	var out ratVec
	for k := range out {
		out[k] = new(big.Rat).Sub(a[k], geoMul(share, way[k]))
	}
	return &out
}

// meet follows the line that two planes share to the third.
func (p *ratPlane) meet(q, r *ratPlane) *ratVec {
	line := ratCross(p.normal, q.normal)
	if ratDot(line, line).Sign() == 0 {
		return nil
	}
	// A direction in p at right angles to the line reaches q.
	on := q.cut(p.at, ratAdd(p.at, ratCross(line, p.normal)))
	return r.cut(*on, ratAdd(*on, line))
}

func ratAdd(a, b ratVec) (s ratVec) {
	for k := range s {
		s[k] = new(big.Rat).Add(a[k], b[k])
	}
	return s
}

func signLetter(sign int) byte { return "-0+"[sign+1] }

// pointWant is the driver's output for a row, and how many of its letters differ
// for the rounded points.
func pointWant(c [pointRow][3]float64, axis int) (want []byte, wrong int) {
	var p [pointRow]ratVec
	for i := range p {
		for k := range 3 {
			p[i][k] = geoRat(c[i][k])
		}
	}
	planes := []*ratPlane{ratThrough(p[0], p[1], p[2]), ratThrough(p[3], p[4], p[5]), ratThrough(p[6], p[7], p[8])}
	var made [5]*ratVec
	if planes[0] != nil {
		made[0], made[2] = planes[0].cut(p[9], p[10]), planes[0].cut(p[10], p[11])
	}
	if planes[1] != nil {
		made[1] = planes[1].cut(p[9], p[10])
	}
	if planes[0] != nil && planes[1] != nil && planes[2] != nil {
		made[3] = planes[0].meet(planes[1], planes[2])
	}
	tip := ratVec{new(big.Rat), new(big.Rat), new(big.Rat)}
	tip[axis].SetInt64(1)
	if upright := newRatPlane(ratCross(tip, ratSub(p[10], p[9])), p[9]); upright != nil {
		made[4] = upright.cut(p[0], p[1])
	}
	points := []ratVec{p[9], p[10]}
	for _, m := range made {
		if m == nil {
			want = append(want, 'n')
			points = append(points, p[11])
			continue
		}
		want = append(want, 'p')
		for k := range 3 {
			near, _ := m[k].Float64()
			want = binary.LittleEndian.AppendUint64(want, math.Float64bits(near+0))
		}
		points = append(points, *m)
	}
	planes = append(planes, ratThrough(points[2], points[4], points[5]))
	rounded := make([]ratVec, len(points))
	for i := range points {
		for k := range 3 {
			near, _ := points[i][k].Float64()
			if math.IsInf(near, 0) {
				rounded[i][k] = points[i][k]
			} else {
				rounded[i][k] = geoRat(near)
			}
		}
	}
	put := func(ask func(at []ratVec) int) {
		sign := ask(points)
		want = append(want, signLetter(sign))
		if ask(rounded) != sign {
			wrong++
		}
	}
	for _, plane := range planes {
		if plane == nil {
			want = append(want, 'n')
			continue
		}
		for k := range points {
			put(func(at []ratVec) int { return plane.height(at[k]).Sign() })
		}
	}
	for i := range points {
		j, l := (i+1)%7, (i+3)%7
		for k := range 3 {
			put(func(at []ratVec) int { return ratCross(ratSub(at[j], at[i]), ratSub(at[l], at[i]))[k].Sign() })
			put(func(at []ratVec) int { return at[i][k].Cmp(at[j][k]) })
			put(func(at []ratVec) int { return at[i][k].Cmp(at[l][k]) })
		}
		for _, other := range []int{j, l} {
			away := ratSub(points[i], points[other])
			want = append(want, map[bool]byte{true: '=', false: '!'}[ratDot(away, away).Sign() == 0])
		}
	}
	return want, wrong
}

func TestGeometryPoints(t *testing.T) {
	builds := buildGeometryDriver(t, pointDriver)
	const rows = 24_000
	input := make([][]byte, rows)
	want := make([][]byte, rows)
	wrong := make([]int, rows)
	workers := min(4, runtime.GOMAXPROCS(0))
	var wait sync.WaitGroup
	for w := range workers {
		wait.Go(func() {
			for i := w; i < rows; i += workers {
				rng := rand.New(rand.NewPCG(0x901, uint64(i)))
				c := pointsOf(rng, pointFamily(i))
				for _, p := range c {
					for _, x := range p {
						input[i] = binary.LittleEndian.AppendUint64(input[i], math.Float64bits(x))
					}
				}
				want[i], wrong[i] = pointWant(c, i%3)
			}
		})
	}
	wait.Wait()
	var all []byte
	for _, row := range input {
		all = append(all, row...)
	}
	for _, exe := range builds {
		run := runNative(t, exe, string(all))
		if run.code != 0 {
			t.Fatalf("%s exited %d\n%s", exe, run.code, run.stderr)
		}
		at := 0
		for i, row := range want {
			got := run.stdout[at:min(at+len(row), len(run.stdout))]
			if got != string(row) {
				t.Fatalf("%s: row %d (%s) is\n%q, want\n%q\n%x", exe, i, pointFamilies[pointFamily(i)], got, row, orientFloats(input[i]))
			}
			at += len(row)
		}
		if at != len(run.stdout) {
			t.Fatalf("%s wrote %d bytes, want %d", exe, len(run.stdout), at)
		}
	}
	var count, missed [len(pointFamilies)]int
	for i, n := range wrong {
		count[pointFamily(i)]++
		if n > 0 {
			missed[pointFamily(i)]++
		}
	}
	for f, name := range pointFamilies {
		t.Logf("%-8s %d rows, rounded points give a wrong answer on %d", name, count[f], missed[f])
		if isPointBundle(f) && missed[f] < count[f]/2 {
			t.Errorf("the %s rows are too easy", name)
		}
	}
}
