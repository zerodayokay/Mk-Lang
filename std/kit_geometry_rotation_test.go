// Why: rotations and cameras need sines and square roots, which rationals lack.
//
// What: checkRotation and checkProjection, two parts of TestGeometryExact, and
// the vector helpers over math/big.Float.
//
// How: evaluate the textbook formulas at geoPrec bits. Rodrigues' formula
// checks the quaternion, and slopes in the camera's frame check the pixels.

package std

import (
	"math"
	"math/big"
	"math/rand/v2"
	"slices"
	"testing"
)

// geoPrec leaves over 200 correct bits after any cancellation in the rows.
const geoPrec = 512

func geoFloat(x *big.Rat) *big.Float { return new(big.Float).SetPrec(geoPrec).SetRat(x) }

func geoLen(v []*big.Float) *big.Float {
	sum := bnp(geoPrec)
	for _, x := range v {
		sum.Add(sum, bnp(geoPrec).Mul(x, x))
	}
	return sum.Sqrt(sum)
}

func geoProduct(a, b *big.Float) *big.Float { return bnp(geoPrec).Mul(a, b) }

func geoDot(a, b []*big.Float) *big.Float {
	sum := bnp(geoPrec)
	for i := range a {
		sum.Add(sum, geoProduct(a[i], b[i]))
	}
	return sum
}

func geoCross(a, b []*big.Float) []*big.Float {
	out := make([]*big.Float, 3)
	for i := range out {
		j, k := (i+1)%3, (i+2)%3
		out[i] = bnp(geoPrec).Sub(geoProduct(a[j], b[k]), geoProduct(a[k], b[j]))
	}
	return out
}

func geoVector(xs ...float64) []*big.Float {
	var out []*big.Float
	for _, x := range xs {
		out = append(out, bfp(x, geoPrec))
	}
	return out
}

func geoUnit(v []*big.Float) []*big.Float {
	length := geoLen(v)
	var out []*big.Float
	for _, x := range v {
		out = append(out, bnp(geoPrec).Quo(x, length))
	}
	return out
}

// geoRadians converts an exact angle in degrees.
func geoRadians(degrees *big.Rat) *big.Float {
	x := geoProduct(geoFloat(degrees), bigPiAt(geoPrec))
	return x.Quo(x, bfp(180, geoPrec))
}

// quaternionMatrix is the exact rotation matrix of q at any length.
func quaternionMatrix(q []float64) [3][3]*big.Rat {
	c := [4]*big.Rat{geoRat(q[0]), geoRat(q[1]), geoRat(q[2]), geoRat(q[3])}
	square := new(big.Rat)
	for _, x := range c {
		square.Add(square, geoMul(x, x))
	}
	var m [3][3]*big.Rat
	for i := range 3 {
		j, k := (i+1)%3, (i+2)%3
		both, turn := geoMul(c[j], c[k]), geoMul(c[i], c[3])
		m[i][i] = geoSum(square, geoMul(big.NewRat(-2, 1), geoSum(geoMul(c[j], c[j]), geoMul(c[k], c[k]))))
		m[j][k] = geoMul(big.NewRat(2, 1), new(big.Rat).Sub(both, turn))
		m[k][j] = geoMul(big.NewRat(2, 1), geoSum(both, turn))
	}
	for i := range 3 {
		for j := range 3 {
			m[i][j].Quo(m[i][j], square)
		}
	}
	return m
}

func checkRotation(t *testing.T, builds []string) {
	rng := rand.New(rand.NewPCG(0x907, 0x7a710))
	var rows [][]float64
	for i := range 2000 {
		some := func(count, spread int) []float64 {
			exp, out := 0, make([]float64, count)
			if i%2 == 1 && spread > 0 {
				exp = rng.IntN(2*spread+1) - spread
			}
			for j := range out {
				out[j] = math.Ldexp(2*rng.Float64()-1, exp)
			}
			return out
		}
		degrees := 720 * (2*rng.Float64() - 1)
		switch i % 5 {
		case 1:
			degrees = float64(45 * (rng.IntN(33) - 16))
		case 2:
			degrees = math.Ldexp(degrees, rng.IntN(60))
		case 3:
			degrees = math.Ldexp(degrees, -rng.IntN(1000))
		}
		rows = append(rows, slices.Concat(some(3, 1020), []float64{degrees}, some(3, 1024),
			some(4, 400), some(4, 400), some(3, 1000), some(3, 1000), []float64{3*rng.Float64() - 1}))
	}
	one := big.NewRat(1, 1)
	for i, out := range geometryResults(t, builds, "rotation", rows, 42) {
		row := rows[i]
		check := func(what string, k int, got float64, want, tolerance *big.Rat) {
			t.Helper()
			if !geoNear(got, want, tolerance) {
				near, _ := want.Float64()
				t.Fatalf("row %d %s %d: got %v, want %v\nin  %x", i, what, k, got, near, row)
			}
		}

		// Whole turns come off exactly, towards the half turn nearest zero.
		degrees := geoRat(row[3])
		turns, _ := geoFloat(new(big.Rat).Quo(degrees, big.NewRat(360, 1))).Int(nil)
		rest := new(big.Rat).Sub(degrees, geoMul(big.NewRat(360, 1), new(big.Rat).SetInt(turns)))
		if geoAbs(rest).Cmp(big.NewRat(180, 1)) > 0 {
			rest.Sub(rest, big.NewRat(int64(360*rest.Sign()), 1))
		}
		axis := geoUnit(geoVector(row[:3]...))
		sin, cos := bigSinCosP(geoRadians(geoMul(rest, big.NewRat(1, 2))), geoPrec)
		for k := range 4 {
			want := cos
			if k < 3 {
				want = geoProduct(axis[k], sin)
			}
			exact, _ := want.Rat(nil)
			check("axis and angle", k, out[k], exact, geoErr(8, one))
		}

		// Rodrigues' formula at the full angle.
		v := geoVector(row[4:7]...)
		size := geoSum(geoAbs(geoRat(row[4])), geoAbs(geoRat(row[5])), geoAbs(geoRat(row[6])))
		sin, cos = bigSinCosP(geoRadians(rest), geoPrec)
		along := geoProduct(geoDot(axis, v), bnp(geoPrec).Sub(bfp(1, geoPrec), cos))
		for k, side := range geoCross(axis, v) {
			sum := bnp(geoPrec).Add(geoProduct(v[k], cos), geoProduct(side, sin))
			exact, _ := sum.Add(sum, geoProduct(axis[k], along)).Rat(nil)
			check("rotated vector", k, out[4+k], exact, geoErr(32, size))
		}

		q, r := row[7:11], row[11:15]
		for k := range 4 {
			terms := []*big.Rat{geoMul(geoRat(q[3]), geoRat(r[3]))}
			if k < 3 {
				// The vector part is qw r + rw q + q x r.
				a, b := (k+1)%3, (k+2)%3
				terms = []*big.Rat{
					geoMul(geoRat(q[3]), geoRat(r[k])), geoMul(geoRat(r[3]), geoRat(q[k])),
					geoMul(geoRat(q[a]), geoRat(r[b])), geoMul(geoRat(-q[b]), geoRat(r[a])),
				}
			} else {
				for a := range 3 {
					terms = append(terms, geoMul(geoRat(-q[a]), geoRat(r[a])))
				}
			}
			sum, size := geoSum(terms...), new(big.Rat)
			for _, x := range terms {
				size.Add(size, geoAbs(x))
			}
			check("product", k, out[7+k], sum, geoErr(4, size))
		}

		length := geoLen(geoVector(q...))
		for k := range 4 {
			exact, _ := bnp(geoPrec).Quo(bfp(q[k], geoPrec), length).Rat(nil)
			check("unit", k, out[11+k], exact, geoErr(5, geoAbs(exact)))
		}
		matrix := quaternionMatrix(q)
		for a := range 3 {
			turned := new(big.Rat)
			for b := range 3 {
				turned.Add(turned, geoMul(matrix[a][b], geoRat(row[4+b])))
				scale := geoRat(row[18+b])
				check("placement", 4*a+b, out[18+4*a+b], geoMul(matrix[a][b], scale), geoErr(10, geoAbs(scale)))
			}
			check("turned vector", a, out[15+a], turned, geoErr(14, size))
			check("translation", a, out[18+4*a+3], geoRat(row[15+a]), new(big.Rat))
		}

		rational := func(x *big.Float) *big.Rat {
			exact, _ := x.Rat(nil)
			return exact
		}
		// Turn names the axis on the side where the turn is at most half a circle.
		from, to := geoUnit(geoVector(q...)), geoUnit(geoVector(r...))
		around, half := geoTurn(from)
		sin, cos = bigSinCosP(geoRadians(geoMul(geoRat(out[33]), big.NewRat(1, 2))), geoPrec)
		check("turn", 3, 0, rational(bnp(geoPrec).Sub(geoProduct(sin, half[1]), geoProduct(cos, half[0]))), geoErr(8, one))
		if out[33] < 0 || out[33] > 180 {
			t.Fatalf("row %d turns by %v degrees", i, out[33])
		}
		// Slerp turns by a share of the angle about the axis between both.
		back := []*big.Float{bnp(geoPrec).Neg(from[0]), bnp(geoPrec).Neg(from[1]), bnp(geoPrec).Neg(from[2]), from[3]}
		way, whole := geoTurn(geoCompose(to, back))
		sin, cos = bigSinCosP(geoProduct(geoAngle(whole), bfp(row[21], geoPrec)), geoPrec)
		between := geoCompose([]*big.Float{geoProduct(way[0], sin), geoProduct(way[1], sin), geoProduct(way[2], sin), cos}, from)
		// Beyond the way from one to the other a whole turn may be taken off, which
		// gives the opposite quaternion. It is the same rotation when all four change.
		if share := row[21]; (share < 0 || share > 1) && geoDot(between, geoVector(out[34:38]...)).Sign() < 0 {
			for _, x := range between {
				x.Neg(x)
			}
		}
		// A quaternion and its opposite are one rotation, and a basis knows no sign.
		sign := bfp(1, geoPrec)
		if geoDot(from, geoVector(out[38:42]...)).Sign() < 0 {
			sign.Neg(sign)
		}
		for k := range 4 {
			if k < 3 {
				check("axis", k, out[30+k], rational(around[k]), geoErr(8, one))
			}
			check("between", k, out[34+k], rational(between[k]), geoErr(24, one))
			check("basis", k, out[38+k], rational(geoProduct(sign, from[k])), geoErr(24, one))
		}
	}
}

// geoCompose is the product of two quaternions, of which b acts first.
func geoCompose(a, b []*big.Float) []*big.Float {
	out := geoCross(a[:3], b[:3])
	for k := range out {
		out[k].Add(out[k], geoProduct(a[3], b[k])).Add(out[k], geoProduct(b[3], a[k]))
	}
	w := geoProduct(a[3], b[3])
	return append(out, w.Sub(w, geoDot(a[:3], b[:3])))
}

// geoTurn is the axis of a unit quaternion with a real part above zero, and
// the sine and cosine of half its angle.
func geoTurn(q []*big.Float) (axis []*big.Float, half [2]*big.Float) {
	axis = geoUnit(q[:3])
	if q[3].Sign() < 0 {
		for _, x := range axis {
			x.Neg(x)
		}
	}
	return axis, [2]*big.Float{geoLen(q[:3]), bnp(geoPrec).Abs(q[3])}
}

// geoAngle is the angle of a sine and a cosine. Each step triples the digits.
func geoAngle(of [2]*big.Float) *big.Float {
	s, _ := of[0].Float64()
	c, _ := of[1].Float64()
	angle := bfp(math.Atan2(s, c), geoPrec)
	for range 3 {
		sin, cos := bigSinCosP(angle, geoPrec)
		angle.Add(angle, bnp(geoPrec).Sub(geoProduct(of[0], cos), geoProduct(of[1], sin)))
	}
	return angle
}

func checkProjection(t *testing.T, builds []string) {
	rng := rand.New(rand.NewPCG(0xca3, 0x9123))
	some := func(size float64) float64 { return size * (2*rng.Float64() - 1) }
	var rows [][]float64
	for i := range 2000 {
		unit := math.Ldexp(1, []int{0, 0, -300, 300, 1000}[i%5])
		row := make([]float64, 0, 16)
		for range 6 { // the eye and the target
			row = append(row, some(100)*unit)
		}
		row = append(row, some(1), some(1), some(1), 1+178*rng.Float64())
		row = append(row, float64(1+rng.IntN(4000)), float64(1+rng.IntN(4000)), rng.ExpFloat64()+0.01)
		for range 3 {
			row = append(row, some(100)*unit)
		}
		rows = append(rows, row)
	}
	seen, hidden := 0, 0
	for i, out := range geometryResults(t, builds, "projection", rows, 3) {
		row := rows[i]
		eye, target, up := geoVector(row[:3]...), geoVector(row[3:6]...), geoUnit(geoVector(row[6:9]...))
		point := geoVector(row[13:]...)
		var back, away []*big.Float
		for k := range 3 {
			back = append(back, bnp(geoPrec).Sub(eye[k], target[k]))
			away = append(away, bnp(geoPrec).Sub(point[k], eye[k]))
		}
		back, away = geoUnit(back), geoUnit(away)
		side := geoCross(up, back)
		tilt, _ := geoLen(side).Float64()
		right := geoUnit(side)
		depth := geoDot(away, back)
		depth.Neg(depth)
		cosine, _ := depth.Float64()
		if math.Abs(cosine) < 1e-12 {
			continue // rounding decides which side of the eye it is on
		}
		if out[0] != 1 {
			if cosine > 0 {
				t.Fatalf("row %d misses a point in front of the eye\nin %x", i, row)
			}
			hidden++
			continue
		}
		if cosine < 0 {
			t.Fatalf("row %d shows a point behind the eye\nin %x", i, row)
		}
		seen++
		sin, cos := bigSinCosP(geoRadians(geoMul(geoRat(row[9]), big.NewRat(1, 2))), geoPrec)
		// Pixels per unit of slope, the same across and down.
		scale := geoProduct(bfp(row[11]/2, geoPrec), cos.Quo(cos, sin))
		scale.Quo(scale, depth)
		x := geoProduct(geoDot(away, right), scale)
		y := geoProduct(geoDot(away, geoCross(back, right)), scale)
		x.Add(x, bfp(row[10]/2, geoPrec))
		y.Sub(bfp(row[11]/2, geoPrec), y)
		// The frame's error grows with a nearly parallel up direction, and a
		// slope multiplies it once more.
		reach, _ := scale.Float64()
		tolerance := geoRat((64*reach/cosine/tilt + 16*(row[10]+row[11])) * 0x1p-53)
		for k, want := range []*big.Float{x, y} {
			exact, _ := want.Rat(nil)
			if !geoNear(out[1+k], exact, tolerance) {
				near, _ := want.Float64()
				t.Fatalf("row %d coordinate %d: got %v, want %v\nin %x", i, k, out[1+k], near, row)
			}
		}
	}
	if seen < 300 || hidden < 300 {
		t.Fatalf("%d points in front and %d behind do not exercise both", seen, hidden)
	}
	t.Logf("%d points in front, %d behind", seen, hidden)
}
