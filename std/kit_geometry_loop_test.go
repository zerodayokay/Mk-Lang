// Why: AreaVector promises an error bound that does not grow with the distance
// from the origin, and a caller scales its tolerances by it.
//
// What: checkLoop, a part of TestGeometryExact: random, thin, distant and huge
// loops against exact rationals, and the same sum taken from the origin.
//
// How: the exact vector is half the sum of cross products of the coordinates
// relative to the first point. The bound counts the magnitudes of the same
// products. The sum from the origin has to break it, or no loop is far enough.

package std

import (
	"math"
	"math/big"
	"math/rand/v2"
	"testing"
)

const loopKinds = 5

// loopRow is the number of points of a loop and their coordinates.
func loopRow(rng *rand.Rand, kind int) []float64 {
	some := func(size float64) float64 { return size * (2*rng.Float64() - 1) }
	n := 3 + rng.IntN(38)
	var u, v, base [3]float64
	for k := range 3 {
		u[k], v[k] = some(1), some(1)
		switch kind {
		case 1: // far from the origin
			base[k] = some(math.Ldexp(1, 20+rng.IntN(30)))
		case 2: // thin, so that nearly everything cancels
			v[k] = u[k] + some(1e-9)
		}
	}
	size := 1.0
	switch kind {
	case 3:
		size = 0x1p498
	case 4:
		size = 0x1p-480
	}
	row := []float64{float64(n)}
	for i := range n {
		sin, cos := math.Sincos(2 * math.Pi * float64(i) / float64(n))
		r := 0.2 + rng.Float64() // dents
		for k := range 3 {
			row = append(row, size*(base[k]+r*cos*u[k]+r*sin*v[k]+some(0.01)))
		}
	}
	return row
}

func checkLoop(t *testing.T, builds []string) {
	rng := rand.New(rand.NewPCG(0xa4ea, 0x100b))
	var rows [][]float64
	for i := range 4000 {
		rows = append(rows, loopRow(rng, i%loopKinds))
	}
	lost := 0
	for i, got := range geometryResults(t, builds, "loop", rows, 3) {
		n, points := int(rows[i][0]), rows[i][1:]
		at := func(j, k int) *big.Rat {
			return new(big.Rat).Sub(geoRat(points[3*j+k]), geoRat(points[k]))
		}
		broken := false
		for k := range 3 {
			a, b := (k+1)%3, (k+2)%3
			sum, size, naive := new(big.Rat), new(big.Rat), 0.0
			for j := range n {
				next := (j + 1) % n
				left, right := geoMul(at(j, a), at(next, b)), geoMul(at(j, b), at(next, a))
				sum.Add(sum, left).Sub(sum, right)
				size.Add(size, geoAbs(left)).Add(size, geoAbs(right))
				naive += float64(points[3*j+a]*points[3*next+b]) - float64(points[3*j+b]*points[3*next+a])
			}
			half := big.NewRat(1, 2)
			want, bound := geoMul(half, sum), geoErr(float64(n+2), geoMul(half, size))
			if !geoNear(got[k], want, bound) {
				t.Fatalf("row %d kind %d component %d is %g, want %s\n%x", i, i%loopKinds, k, got[k], want.FloatString(20), rows[i])
			}
			broken = broken || !geoNear(naive/2, want, bound)
		}
		if broken && i%loopKinds == 1 {
			lost++
		}
	}
	if lost < len(rows)/loopKinds*9/10 {
		t.Fatalf("the sum from the origin breaks the bound on only %d of %d distant loops", lost, len(rows)/loopKinds)
	}
	t.Logf("%d loops of 3 to 40 points, the sum from the origin breaks the bound on %d of %d distant ones", len(rows), lost, len(rows)/loopKinds)
}
