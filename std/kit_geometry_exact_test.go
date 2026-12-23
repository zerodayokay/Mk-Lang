// Why: a transform that is slightly wrong still draws a plausible picture.
//
// What: TestGeometryExact compares kits/geometry with exact arithmetic. This
// file holds the driver, the affine comparison and the rational helpers.
//
// How: a driver reads f64 bit patterns and writes the kit's results the same
// way. The affine answers are rational, so math/big.Rat holds them exactly.
// Each tolerance is a count of rounding errors relative to the magnitudes that
// were summed. The dev and release builds must agree in every bit.

package std

import (
	"encoding/binary"
	"math"
	"math/big"
	"math/rand/v2"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"
)

// A determinant below this share of its summed products counts as zero.
// Between the two bounds rounding may decide either way.
const (
	geoSingularLow  = 0.9e-14
	geoSingularHigh = 1.1e-14
)

const geometryManifest = `const Package = pkg.Package(
    name: "exact",
    mk: "0.14",
    bins: [pkg.Bin(name: "exact", root: ".", subsystem: "console")],
    deps: [pkg.Dep(name: "geometry", kit: "geometry")],
)
`

const geometryDriver = `import geometry
import std.binary

Real(input: mut binary.Cursor): f64 {
    return f64.FromBits(input.U64().Must())
}

Triple(input: mut binary.Cursor): geometry.Vec3 {
    x := Real(input)
    y := Real(input)
    return geometry.V3(x, y, Real(input))
}

Turn(input: mut binary.Cursor): geometry.Quat {
    v := Triple(input)
    return geometry.Quat(x: v.x, y: v.y, z: v.z, w: Real(input))
}

Matrix(input: mut binary.Cursor): geometry.Affine {
    var m := geometry.Affine.Identity()
    for i in 0..12 {
        m.m[i] = Real(input)
    }
    return m
}

Put(out: mut binary.Writer, xs: []f64) {
    for x in xs {
        out.PutU64(x.Bits()).Must()
    }
}

PutTriple(out: mut binary.Writer, v: geometry.Vec3) {
    Put(out, &[v.x, v.y, v.z])
}

PutTurn(out: mut binary.Writer, q: geometry.Quat) {
    Put(out, &[q.x, q.y, q.z, q.w])
}

// An absent result is a zero and as many zeros as the values it lacks.
PutAbsent(out: mut binary.Writer, values: int) {
    for _ in 0..values + 1 {
        Put(out, &[0.0])
    }
}

Affine(input: mut binary.Cursor, out: mut binary.Writer) {
    a := Matrix(input)
    b := Matrix(input)
    p := Triple(input)
    n := Triple(input)
    lo := Triple(input)
    box := a.Bounds(geometry.Bounds(lo, hi: Triple(input)))
    Put(out, &a.Mul(b).m)
    PutTriple(out, a.Point(p))
    PutTriple(out, a.Direction(p))
    Put(out, &[a.Det()])
    if inv := a.Inverse() {
        Put(out, &[1.0])
        Put(out, &inv.m)
    } else {
        PutAbsent(out, 12)
    }
    if normal := a.Normal(n) {
        Put(out, &[1.0])
        PutTriple(out, normal)
    } else {
        PutAbsent(out, 3)
    }
    PutTriple(out, box.lo)
    PutTriple(out, box.hi)
    if rows := a.Narrow() {
        Put(out, &[1.0])
        for x in rows {
            Put(out, &[f64(x)])
        }
    } else {
        PutAbsent(out, 12)
    }
}

Rotation(input: mut binary.Cursor, out: mut binary.Writer) {
    axis := Triple(input)
    turn := geometry.Quat.Around(axis, Real(input)).Must()
    v := Triple(input)
    q := Turn(input)
    r := Turn(input)
    move := Triple(input)
    PutTurn(out, turn)
    PutTriple(out, turn.Rotate(v))
    PutTurn(out, q.Mul(r))
    PutTurn(out, q.Unit().Must())
    PutTriple(out, q.Rotate(v))
    Put(out, &geometry.Affine.New(move, q, Triple(input)).m)
    one := q.Turn().Must()
    PutTriple(out, one.axis)
    Put(out, &[one.degrees])
    PutTurn(out, q.Slerp(r, Real(input)).Must())
    axes := geometry.Basis(
        u: q.Rotate(geometry.V3(1.0, 0.0, 0.0)),
        v: q.Rotate(geometry.V3(0.0, 1.0, 0.0)),
        n: q.Rotate(geometry.V3(0.0, 0.0, 1.0)),
    )
    PutTurn(out, axes.Rotation().Must())
}

Projection(input: mut binary.Cursor, out: mut binary.Writer) {
    eye := Triple(input)
    target := Triple(input)
    up := Triple(input)
    fov := Real(input)
    width := Cast[int](Real(input))
    height := Cast[int](Real(input))
    focus := Real(input)
    camera := geometry.Camera.New(eye, target, up, fov, width, height, focus).Must()
    if pixel := camera.Project(Triple(input)) {
        Put(out, &[1.0, pixel.x, pixel.y])
    } else {
        PutAbsent(out, 2)
    }
}

Loop(input: mut binary.Cursor, out: mut binary.Writer) {
    n := Cast[int](Real(input))
    var points: [40]geometry.Vec3 = [geometry.Splat(0.0); 40]
    for i in 0..n {
        points[i] = Triple(input)
    }
    PutTriple(out, geometry.AreaVector(points[..n]))
}

export Main(sys: &System): ReadError|WriteError|OutOfMemory!void {
    var stdin := sys.Stdin()
    data := try sys.arena.Slice[u8](1 << 22)
    n := try stdin.ReadAll(data)
    var input := binary.Cursor.New(data[..n], binary.Little)
    space := try sys.arena.Slice[u8](1 << 22)
    var out := binary.Writer.New(space, binary.Little)
    for input.Remaining() > 0 {
        match sys.args[1] {
            "affine" { Affine(mut input, mut out) }
            "rotation" { Rotation(mut input, mut out) }
            "loop" { Loop(mut input, mut out) }
            _ { Projection(mut input, mut out) }
        }
    }
    size := out.Position()
    var stdout := sys.Stdout()
    try stdout.Bytes(space[..size])
}
`

func TestGeometryExact(t *testing.T) {
	builds := buildGeometryDriver(t, geometryDriver)
	t.Run("affine", func(t *testing.T) { checkAffine(t, builds) })
	t.Run("rotation", func(t *testing.T) { checkRotation(t, builds) })
	t.Run("projection", func(t *testing.T) { checkProjection(t, builds) })
	t.Run("loop", func(t *testing.T) { checkLoop(t, builds) })
}

// buildGeometryDriver returns a dev and a release build of driver over this
// tree's kit.
func buildGeometryDriver(t *testing.T, driver string) []string {
	t.Helper()
	repo, err := filepath.Abs("..")
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	for name, text := range map[string]string{"pkg.mk": geometryManifest, "main.mk": driver} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(text), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	env := []string{"MK_KITS=" + filepath.Join(repo, "kits"), "MK_CACHE=" + t.TempDir()}
	var builds []string
	for _, flags := range [][]string{nil, {"--release"}} {
		exe := filepath.Join(dir, "exact"+strings.Join(flags, ""))
		if runtime.GOOS == "windows" {
			exe += ".exe"
		}
		args := append(append([]string{"build"}, flags...), "-j", "2", "-o", exe, ".")
		if log, code := mkCmdEnv(t, dir, filepath.Join(repo, "std"), env, args...); code != 0 {
			if strings.Contains(log, "no usable LLVM") {
				t.Skipf("needs the LLVM toolchain: %s", log)
			}
			t.Fatalf("mk %v exited %d\n%s", args, code, log)
		}
		builds = append(builds, exe)
	}
	return builds
}

// geometryResults runs both builds and returns width values per input row.
func geometryResults(t *testing.T, builds []string, mode string, rows [][]float64, width int) [][]float64 {
	t.Helper()
	var input []byte
	for _, row := range rows {
		for _, x := range row {
			input = binary.LittleEndian.AppendUint64(input, math.Float64bits(x))
		}
	}
	var outputs []string
	for _, exe := range builds {
		run := runNative(t, exe, string(input), mode)
		if run.code != 0 || len(run.stdout) != 8*width*len(rows) {
			t.Fatalf("%s exited %d with %d bytes for %d rows\n%s", exe, run.code, len(run.stdout), len(rows), run.stderr)
		}
		outputs = append(outputs, run.stdout)
	}
	if outputs[0] != outputs[1] {
		t.Fatal("dev and release builds give different bits")
	}
	results := make([][]float64, len(rows))
	for i := range results {
		for j := range width {
			bits := binary.LittleEndian.Uint64([]byte(outputs[0][8*(i*width+j):][:8]))
			results[i] = append(results[i], math.Float64frombits(bits))
		}
	}
	return results
}

func geoRat(x float64) *big.Rat { return new(big.Rat).SetFloat64(x) }

func geoSum(xs ...*big.Rat) *big.Rat {
	sum := new(big.Rat)
	for _, x := range xs {
		sum.Add(sum, x)
	}
	return sum
}

func geoMul(xs ...*big.Rat) *big.Rat {
	product := big.NewRat(1, 1)
	for _, x := range xs {
		product.Mul(product, x)
	}
	return product
}

func geoAbs(x *big.Rat) *big.Rat { return new(big.Rat).Abs(x) }

// geoErr is n rounding errors relative to size, plus what gradual underflow
// can lose in as many steps.
func geoErr(n float64, size *big.Rat) *big.Rat {
	return geoSum(geoMul(geoRat(n*0x1p-53), size), geoRat(n*0x1p-1074))
}

// geoNear reports whether got is within tolerance of want. An infinity is
// right exactly when the tolerance reaches what rounds to it.
func geoNear(got float64, want, tolerance *big.Rat) bool {
	overflow := new(big.Rat).SetInt(new(big.Int).Sub(new(big.Int).Lsh(big.NewInt(1), 1024), new(big.Int).Lsh(big.NewInt(1), 970)))
	low := new(big.Rat).Sub(want, tolerance)
	high := new(big.Rat).Add(want, tolerance)
	switch {
	case math.IsNaN(got):
		return false
	case math.IsInf(got, 1):
		return high.Cmp(overflow) >= 0
	case math.IsInf(got, -1):
		return low.Cmp(overflow.Neg(overflow)) <= 0
	}
	x := geoRat(got)
	return low.Cmp(x) <= 0 && x.Cmp(high) <= 0
}

// geoMatrix is the exact determinant of a 3x4 matrix, its cofactors, and the
// same sums over magnitudes, which bound the rounding errors.
type geoMatrix struct {
	m             [12]*big.Rat
	cofactor, mag [3][3]*big.Rat
	det, size     *big.Rat
}

func newGeoMatrix(m []float64) *geoMatrix {
	g := &geoMatrix{det: new(big.Rat), size: new(big.Rat)}
	for i := range g.m {
		g.m[i] = geoRat(m[i])
	}
	for i := range 3 {
		for j := range 3 {
			at := func(r, c int) *big.Rat { return g.m[4*((i+r)%3)+(j+c)%3] }
			p, q := geoMul(at(1, 1), at(2, 2)), geoMul(at(1, 2), at(2, 1))
			g.cofactor[i][j] = new(big.Rat).Sub(p, q)
			g.mag[i][j] = geoSum(geoAbs(p), geoAbs(q))
		}
	}
	for j := range 3 {
		g.det.Add(g.det, geoMul(g.m[j], g.cofactor[0][j]))
		g.size.Add(g.size, geoMul(geoAbs(g.m[j]), g.mag[0][j]))
	}
	return g
}

// share is |det| / size, or zero for a matrix whose products all vanish.
func (g *geoMatrix) share() float64 {
	if g.size.Sign() == 0 {
		return 0
	}
	x, _ := new(big.Rat).Quo(geoAbs(g.det), g.size).Float64()
	return x
}

// geoTransform is row r of m applied to (v, w), and its summed magnitudes.
func geoTransform(m [12]*big.Rat, r int, v [3]*big.Rat, w int64) (sum, size *big.Rat) {
	terms := []*big.Rat{geoMul(m[4*r+3], big.NewRat(w, 1))}
	for c := range 3 {
		terms = append(terms, geoMul(m[4*r+c], v[c]))
	}
	sum = geoSum(terms...)
	for i := range terms {
		terms[i] = geoAbs(terms[i])
	}
	return sum, geoSum(terms...)
}

func geoTriple(xs []float64) [3]*big.Rat {
	return [3]*big.Rat{geoRat(xs[0]), geoRat(xs[1]), geoRat(xs[2])}
}

// affineKinds is how many families of matrices affineRow knows.
const affineKinds = 7

// affineRow draws matrices A and B, a point, a normal and an ordered box.
func affineRow(rng *rand.Rand, kind int) []float64 {
	some := func(size float64) float64 { return size * (2*rng.Float64() - 1) }
	matrix := func() []float64 {
		m := make([]float64, 12)
		for i := range m {
			m[i] = some(10)
		}
		switch kind {
		case 1: // small integers, singular about once in ten rows
			for i := range m {
				m[i] = float64(rng.IntN(5) - 2)
			}
		case 2: // independent scales per row and column
			for k := range 6 {
				exp := rng.IntN(601) - 300
				for i := range 12 {
					if i%4 != 3 && (k < 3 && i/4 == k || k >= 3 && i%4 == k-3) {
						m[i] = math.Ldexp(m[i], exp)
					}
				}
			}
		case 3: // a row close to a combination of the others
			gap := math.Ldexp(1, -20-rng.IntN(40))
			x, y := some(2), some(2)
			for c := range 3 {
				m[8+c] = x*m[c] + y*m[4+c] + some(gap)
			}
		case 4: // the whole matrix near one end of the exponent range
			exp := []int{-1070, -1022, -500, 500, 1018}[rng.IntN(5)]
			for i := range m {
				m[i] = math.Ldexp(m[i], exp)
			}
		case 6: // independent scales per coefficient, a third of them zero
			for i := range m {
				m[i] = math.Ldexp(m[i], rng.IntN(1601)-800)
				if rng.IntN(3) == 0 {
					m[i] = 0
				}
			}
		case 5: // powers of two, with partial sums that overflow
			for i := range m {
				m[i] = []float64{0, 1, -1, 2, -2, 0.5}[rng.IntN(6)]
				if i%4 == 3 {
					m[i] = math.Ldexp(some(1), 1024)
				}
			}
		}
		return m
	}
	row := slices.Concat(matrix(), matrix())
	exp := 0
	if kind == 5 {
		exp = 1021
	}
	for range 6 {
		if kind == 6 {
			exp = rng.IntN(401) - 200
		}
		row = append(row, math.Ldexp(some(8), exp))
	}
	var low, high []float64
	for range 3 {
		a, b := math.Ldexp(some(8), exp), math.Ldexp(some(8), exp)
		low, high = append(low, min(a, b)), append(high, max(a, b))
	}
	return slices.Concat(row, low, high)
}

func checkAffine(t *testing.T, builds []string) {
	rng := rand.New(rand.NewPCG(0x3a7, 0xaff1e))
	var rows [][]float64
	for i := range 3500 {
		rows = append(rows, affineRow(rng, i%affineKinds))
	}
	inverses, refused := 0, 0
	for i, out := range geometryResults(t, builds, "affine", rows, 55) {
		row := rows[i]
		fail := func(what string, args ...any) {
			t.Helper()
			t.Fatalf("row %d kind %d %s %v\nin  %x\nout %x", i, i%affineKinds, what, args, row, out)
		}
		take := func(n int) []float64 {
			part := out[:n]
			out = out[n:]
			return part
		}
		a, b := newGeoMatrix(row[:12]), newGeoMatrix(row[12:24])
		p, n, lo, hi := geoTriple(row[24:]), geoTriple(row[27:]), geoTriple(row[30:]), geoTriple(row[33:])

		product := take(12)
		for c := range 4 {
			column, w := [3]*big.Rat{b.m[c], b.m[4+c], b.m[8+c]}, int64(c/3)
			for r := range 3 {
				want, size := geoTransform(a.m, r, column, w)
				if !geoNear(product[4*r+c], want, geoErr(4, size)) {
					fail("product", r, c)
				}
			}
		}
		for w := int64(1); w >= 0; w-- {
			for r, got := range take(3) {
				want, size := geoTransform(a.m, r, p, w)
				if !geoNear(got, want, geoErr(4, size)) {
					fail("vector", w, r)
				}
			}
		}
		if !geoNear(take(1)[0], a.det, geoErr(6, a.size)) {
			fail("determinant")
		}

		share := a.share()
		found, inverse := take(1)[0] == 1, take(12)
		want, fits := exactInverse(a)
		switch {
		case found && (share < geoSingularLow || fits < 0), !found && share > geoSingularHigh && fits > 0:
			fail("inverse exists", found, share)
		case found:
			inverses++
			for k, x := range want {
				if !geoNear(inverse[k], x.value, x.tolerance) {
					fail("inverse", k)
				}
			}
		default:
			refused++
		}

		found, normal := take(1)[0] == 1, take(3)
		if found && share < geoSingularLow || !found && share > geoSingularHigh {
			fail("normal exists", found, share)
		}
		if found {
			checkNormal(a, n, normal, fail)
		}

		box := take(6)
		for r := range 3 {
			ends := [2][3]*big.Rat{}
			for c := range 3 {
				ends[0][c], ends[1][c] = lo[c], hi[c]
				if a.m[4*r+c].Sign() < 0 {
					ends[0][c], ends[1][c] = hi[c], lo[c]
				}
			}
			for side, corner := range ends {
				want, size := geoTransform(a.m, r, corner, 1)
				if !geoNear(box[3*side+r], want, geoErr(4, size)) {
					fail("bounds", side, r)
				}
			}
		}

		found, narrow := take(1)[0] == 1, take(12)
		rounded, finite := make([]float64, 12), true
		for k := range rounded {
			rounded[k] = float64(float32(row[k]))
			finite = finite && !math.IsInf(rounded[k], 0)
		}
		switch {
		case !finite:
			if found {
				fail("narrowed an overflow")
			}
		case found:
			if !slices.Equal(narrow, rounded) || newGeoMatrix(rounded).share() < geoSingularLow && share > geoSingularHigh {
				fail("narrowed", rounded)
			}
		case newGeoMatrix(rounded).share() > geoSingularHigh || share < geoSingularLow:
			fail("refused to narrow", rounded)
		}
	}
	if inverses < 1500 || refused < 300 {
		t.Fatalf("%d inverses and %d refusals do not exercise both", inverses, refused)
	}
	t.Logf("%d rows, %d inverses, %d refused", len(rows), inverses, refused)
}

type geoValue struct{ value, tolerance *big.Rat }

// exactInverse returns the twelve coefficients with their error bounds. fits
// is 1 when all are clearly finite in f64, -1 when one clearly is not, else 0.
func exactInverse(a *geoMatrix) (out [12]geoValue, fits int) {
	if a.det.Sign() == 0 {
		return out, 0
	}
	// A determinant within 6 rounding errors of its size, divided by itself.
	loose := new(big.Rat).Quo(geoMul(big.NewRat(8, 1), a.size), geoAbs(a.det))
	for j := range 3 {
		moved, tolerance := new(big.Rat), new(big.Rat)
		for i := range 3 {
			x := new(big.Rat).Quo(a.cofactor[i][j], a.det)
			mag := new(big.Rat).Quo(a.mag[i][j], geoAbs(a.det))
			bound := geoSum(geoErr(3, mag), geoErr(2, geoAbs(x)), geoErr(1, geoMul(loose, geoAbs(x))))
			out[4*j+i] = geoValue{x, bound}
			offset := a.m[4*i+3]
			moved.Sub(moved, geoMul(x, offset))
			tolerance = geoSum(tolerance, geoMul(bound, geoAbs(offset)), geoErr(4, geoMul(geoAbs(x), geoAbs(offset))))
		}
		out[4*j+3] = geoValue{moved, tolerance}
	}
	fits = 1
	for _, x := range out {
		size := geoAbs(x.value)
		if new(big.Rat).Sub(size, x.tolerance).Cmp(geoRat(math.MaxFloat64)) > 0 {
			return out, -1
		}
		if new(big.Rat).Add(size, x.tolerance).Cmp(geoRat(math.MaxFloat64)) > 0 {
			fits = 0
		}
	}
	return out, fits
}

// checkNormal compares with the inverse transpose times n, made unit length.
func checkNormal(a *geoMatrix, n [3]*big.Rat, got []float64, fail func(string, ...any)) {
	var want, slack []*big.Float
	sign := big.NewRat(int64(a.det.Sign()), 1)
	for i := range 3 {
		sum, size := new(big.Rat), new(big.Rat)
		for j := range 3 {
			sum.Add(sum, geoMul(sign, a.cofactor[i][j], n[j]))
			size.Add(size, geoMul(a.mag[i][j], geoAbs(n[j])))
		}
		want, slack = append(want, geoFloat(sum)), append(slack, geoFloat(size))
	}
	length := geoLen(want)
	// Error in the direction, then a few roundings to reach unit length.
	spread, _ := bnp(geoPrec).Quo(geoLen(slack), length).Float64()
	for i := range want {
		x, _ := bnp(geoPrec).Quo(want[i], length).Rat(nil)
		if !geoNear(got[i], x, geoRat((8+12*spread)*0x1p-53)) {
			fail("normal", i, spread)
		}
	}
}
