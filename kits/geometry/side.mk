// Why: a question about a point of intersection has to be answered for the point
// itself. Asked about its rounded copy, neighbours get answers that contradict
// each other.
// What: the side of a plane on which an exact point lies, and how three exact
// points turn.
// How: ask the nearest f64 places first. Their distance from the points is known,
// so a determinant beyond a bound on all errors together has the right sign.
// Otherwise the whole numbers decide.

import std.math

// With u = 2^-53, a rounded coordinate is off by at most u of its size, and a
// difference of two by u of their summed sizes and u of its own, so by at most 2
// u of the sizes. Say d and e are such differences and s and t the sizes behind
// them. Then d * e is off by at most 2 u (|d| t + |e| s) + 4 u^2 s t. Rounding
// the product and then the difference of two products adds 2 u |d e|, which is
// at most u (|d| t + |e| s). The next powers of two above 3 u and 4 u^2 leave room
// for the rounding of the bound.
const TurnShare: f64 = f64.FromBits(0x3CC0000000000000)      // 2^-51
const TurnShareTwice: f64 = f64.FromBits(0x3980000000000000) // 2^-103

// A height is the sum of three products of a component n of the normal, which is
// off by u |n|, and a difference as above, which is at most s. Each is off by 4 u
// |n| s with its own rounding, and the two sums add 2 u more.
const HeightShare: f64 = f64.FromBits(0x3CD0000000000000) // 2^-50

/// The side of the plane on which a point lies, Zero in the plane. Exact. O(1)
/// where an estimate decides, else four products. Scratch memory in `a` is given
/// back.
export Plane.Side(&self, a: &Arena, p: &Point): OutOfMemory!Sign {
    if sign := self.Estimate(p.near) {
        return sign
    }
    var scratch := try a.Sub()
    defer scratch.Free()
    height := try self.Height(&scratch, p, math.Min(self.exp, p.exp))
    return SignOf(height.Sign())
}

Plane.Estimate(&self, p: Vec3): ?Sign {
    way := p.Sub(self.through)
    size := Sizes(self.normal).Dot(Sizes(p).Add(Sizes(self.through)))
    return Clear(self.normal.Dot(way), HeightShare * size + Floor)
}

// The magnitudes, each raised by what underflow can hide.
Sizes(v: Vec3): Vec3 {
    return V3(
        math.Abs(v.x) + Underflow,
        math.Abs(v.y) + Underflow,
        math.Abs(v.z) + Underflow,
    )
}

/// How three points turn seen from the tip of the axis: Positive when `p`, `q`,
/// `r` turn counterclockwise, Negative when clockwise and Zero when they are on
/// one line in this view. Exact, and the same as Orient2 for the flattened points
/// where these are f64 places. O(1) where an estimate decides, else eleven
/// products. Scratch memory in `a` is given back.
export Axis.Turn(self, a: &Arena, p: &Point, q: &Point, r: &Point): OutOfMemory!Sign {
    if sign := EstimateTurn(self.Flatten(p.near), self.Flatten(q.near), self.Flatten(r.near)) {
        return sign
    }
    var scratch := try a.Sub()
    defer scratch.Free()
    exp := math.Min(p.exp, math.Min(q.exp, r.exp))
    u := try Way(&scratch, p, q, exp)
    v := try Way(&scratch, p, r, exp)
    turn := match self {
        .X { try Minor2(&scratch, &u.y, &v.z, &u.z, &v.y) }
        .Y { try Minor2(&scratch, &u.z, &v.x, &u.x, &v.z) }
        .Z { try Minor2(&scratch, &u.x, &v.y, &u.y, &v.x) }
    }
    return SignOf(turn.Sign())
}

EstimateTurn(a: Vec2, b: Vec2, c: Vec2): ?Sign {
    [d, e, f, g] := [a.x - c.x, b.y - c.y, a.y - c.y, b.x - c.x]
    [s, t] := [Reach(a.x, c.x), Reach(b.y, c.y)]
    [v, w] := [Reach(a.y, c.y), Reach(b.x, c.x)]
    once := math.Abs(d) * t + math.Abs(e) * s + (math.Abs(f) * w + math.Abs(g) * v)
    twice := s * t + v * w
    return Clear(d * e - f * g, TurnShare * once + TurnShareTwice * twice + Floor)
}

// The summed magnitudes of two coordinates, raised by what underflow can hide.
Reach(x: f64, y: f64): f64 {
    return math.Abs(x) + math.Abs(y) + Underflow
}
