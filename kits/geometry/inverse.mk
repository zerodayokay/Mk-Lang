// Why: rays enter an object's space through the inverse, and normals leave it
// through the inverse transpose.
// What: Affine's determinant, checked inverse and surface normals.
// How: cofactors along cyclic indices, in numbers that carry their exponent
// apart, so no product leaves the f64 range on the way. Only the shape of the
// matrix decides whether it is singular.

import std.math

// Below this share of the summed magnitudes of its six products, a determinant
// is mostly rounding error. Scaling a row or a column leaves the share alone.
const Singular: f64 = 1e-14

// part * 2^exp. Zero, or a part that Exponent leaves alone.
struct Wide {
    part: f64
    exp: int
}

Widen(part: f64, exp: int): Wide {
    own := Exponent(math.Abs(part))
    return Wide(part: Adjust(part, -own), exp: exp + own)
}

Wide.Mul(self, o: Wide): Wide {
    return Widen(self.part * o.part, self.exp + o.exp)
}

Wide.Abs(self): Wide {
    return Wide(part: math.Abs(self.part), exp: self.exp)
}

// The quotient as an f64, rounded once more where it is subnormal.
Wide.Over(self, o: Wide): f64 {
    return Adjust(self.part / o.part, self.exp - o.exp)
}

// The largest exponent of a nonzero term. A term that vanishes beside it is
// below any rounding error of the sum.
Top(terms: &[3]Wide): int {
    var top := 0
    var found := false
    for t in terms {
        if t.part != 0.0 && (!found || t.exp > top) {
            top = t.exp
            found = true
        }
    }
    return top
}

Level(terms: &[3]Wide, exp: int): Vec3 {
    return V3(
        Adjust(terms[0].part, terms[0].exp - exp),
        Adjust(terms[1].part, terms[1].exp - exp),
        Adjust(terms[2].part, terms[2].exp - exp),
    )
}

Sum(a: Wide, b: Wide, c: Wide): Wide {
    terms := [a, b, c]
    exp := Top(&terms)
    v := Level(&terms, exp)
    return Widen(v.x + v.y + v.z, exp)
}

// The cofactors by row and column, their determinant, and its six products by
// magnitude.
struct Adjugate {
    of: [3][3]Wide
    det: Wide
    size: Wide
}

Affine.Adjugate(&self): Adjugate {
    zero := Wide(part: 0.0, exp: 0)
    var of: [3][3]Wide = [[zero; 3]; 3]
    var first: [3]Wide = [zero; 3]
    var total: [3]Wide = [zero; 3]
    for i in 0..3 {
        next := (i + 1) % 3
        last := (i + 2) % 3
        for j in 0..3 {
            plus := self.Wide(next, (j + 1) % 3).Mul(self.Wide(last, (j + 2) % 3))
            minus := self.Wide(next, (j + 2) % 3).Mul(self.Wide(last, (j + 1) % 3))
            of[i][j] = Sum(plus, Wide(part: -minus.part, exp: minus.exp), zero)
            if i == 0 {
                x := self.Wide(0, j)
                first[j] = x.Mul(of[0][j])
                total[j] = x.Abs().Mul(Sum(plus.Abs(), minus.Abs(), zero))
            }
        }
    }
    return Adjugate(
        of,
        det: Sum(first[0], first[1], first[2]),
        size: Sum(total[0], total[1], total[2]),
    )
}

Affine.Wide(&self, r: int, c: int): Wide {
    return Widen(self.m[4 * r + c], 0)
}

// False for a non-finite matrix too, since NaN and infinity fail the test.
Adjugate.IsRegular(&self): bool {
    limit := Adjust(self.size.part, self.size.exp - self.det.exp)
    return math.Abs(self.det.part) > Singular * limit
}

/// The signed volume of the transformed unit cube, negative for a mirroring
/// transform. The rounding error is relative to the largest product of three
/// coefficients. The result can overflow or underflow although the transform
/// has an inverse. A non-finite linear part gives a non-finite result. O(1),
/// no allocation.
export nosuspend noalloc Affine.Det(&self): f64 {
    det := self.Adjugate().det
    return Adjust(det.part, det.exp)
}

/// Inverts the transform. Returns none for a non-finite coefficient, for a
/// determinant at most 1e-14 of the summed magnitudes of its six products, or
/// for an inverse outside the f64 range. Uniform or per-axis scale alone never
/// fails the determinant test. The relative error of the result grows as that
/// ratio falls. O(1), no allocation.
export nosuspend noalloc Affine.Inverse(&self): ?Affine {
    adjugate := self.Adjugate()
    if !adjugate.IsRegular() {
        return none
    }
    var out := Affine.Identity()
    for i in 0..3 {
        for j in 0..3 {
            out.m[4 * j + i] = adjugate.of[i][j].Over(adjugate.det)
        }
    }
    back := out.Direction(self.Column(3).Scale(-1.0))
    out.m[3] = back.x
    out.m[7] = back.y
    out.m[11] = back.z
    return if out.IsFinite() { some(out) } else { none }
}

/// The unit normal of the transformed surface, for a normal `n` of any length.
/// It stays perpendicular under nonuniform scale and keeps its side under a
/// mirror, so an outward normal still points outward. The winding of a
/// mirrored triangle reverses instead. Returns none for a zero or non-finite
/// normal and for a linear part that Inverse would call singular. O(1), no
/// allocation.
export nosuspend noalloc Affine.Normal(&self, n: Vec3): ?Vec3 {
    adjugate := self.Adjugate()
    if !adjugate.IsRegular() {
        return none
    }
    // The inverse transpose is the cofactor matrix over the determinant. Only
    // the sign of the determinant affects the direction.
    side := math.CopySign(1.0, adjugate.det.part)
    x := Widen(side * n.x, 0)
    y := Widen(side * n.y, 0)
    z := Widen(side * n.z, 0)
    of := &adjugate.of
    turned := [
        Sum(of[0][0].Mul(x), of[0][1].Mul(y), of[0][2].Mul(z)),
        Sum(of[1][0].Mul(x), of[1][1].Mul(y), of[1][2].Mul(z)),
        Sum(of[2][0].Mul(x), of[2][1].Mul(y), of[2][2].Mul(z)),
    ]
    unit := Level(&turned, Top(&turned)).Unit()
    return if unit.Dot(unit) > 0.0 { some(unit) } else { none }
}
