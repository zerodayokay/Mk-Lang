// Why: cutting faces with each other needs the places where edges and planes
// meet, and one place found in two ways has to come out as one.
// What: Plane, the plane through exact points, and the points where lines and
// planes meet.
// How: homogeneous coordinates in whole numbers. A plane is the four minors of
// its three points, and a point is found the same way from three planes, or as
// the mix of two points that lies on a plane. Nothing is divided.

import std.big
import std.math

/// An exact plane with a positive and a negative side. Only the calls of this
/// package make one. It is a view of words in the arena that it was made in.
export plain view struct Plane {
    // The magnitudes of A, B, C and D in turn, for A x + B y + C z + D * 2^exp =
    // 0. The normal (A, B, C) is not zero.
    words: []u64
    ends: [4]int
    negative: [4]bool
    exp: int
    // The normal scaled by a power of two so that its largest component is
    // between a half and one, and a place on the plane, each rounded once.
    normal: Vec3
    through: Vec3
}

// Three whole numbers, a direction or a place in some unit.
view struct Whole3 {
    x: big.Int
    y: big.Int
    z: big.Int
}

Whole3.Sub(&self, a: &Arena, o: &Whole3): OutOfMemory!Whole3 from a {
    return Whole3(
        x: try self.x.Sub(a, &o.x),
        y: try self.y.Sub(a, &o.y),
        z: try self.z.Sub(a, &o.z),
    )
}

Whole3.Scale(&self, a: &Arena, k: &big.Int): OutOfMemory!Whole3 from a {
    return Whole3(
        x: try self.x.Mul(a, k),
        y: try self.y.Mul(a, k),
        z: try self.z.Mul(a, k),
    )
}

Whole3.Dot(&self, a: &Arena, o: &Whole3): OutOfMemory!big.Int from a {
    x := try self.x.Mul(a, &o.x)
    y := try self.y.Mul(a, &o.y)
    z := try self.z.Mul(a, &o.z)
    return try (try x.Add(a, &y)).Add(a, &z)
}

Whole3.Cross(&self, a: &Arena, o: &Whole3): OutOfMemory!Whole3 from a {
    return Whole3(
        x: try Minor2(a, &self.y, &o.z, &self.z, &o.y),
        y: try Minor2(a, &self.z, &o.x, &self.x, &o.z),
        z: try Minor2(a, &self.x, &o.y, &self.y, &o.x),
    )
}

// p * q - r * s.
Minor2(
    a: &Arena,
    p: &big.Int,
    q: &big.Int,
    r: &big.Int,
    s: &big.Int,
): OutOfMemory!big.Int from a {
    return try (try p.Mul(a, q)).Sub(a, &try r.Mul(a, s))
}

// The numerators in units of 2^exp, which is at most the unit of the point.
Point.Whole(&self, a: &Arena, exp: int): OutOfMemory!Whole3 from a {
    return Whole3(
        x: try self.Part(0).Shl(a, self.exp - exp),
        y: try self.Part(1).Shl(a, self.exp - exp),
        z: try self.Part(2).Shl(a, self.exp - exp),
    )
}

// The way from `p` to `q` times both denominators, in units of 2^exp.
Way(a: &Arena, p: &Point, q: &Point, exp: int): OutOfMemory!Whole3 from a {
    from := try (try p.Whole(a, exp)).Scale(a, &q.Part(Below))
    to := try (try q.Whole(a, exp)).Scale(a, &p.Part(Below))
    return try to.Sub(a, &from)
}

/// The plane through three points. Its positive side is the one from which `p`,
/// `q` and `r` turn counterclockwise. None when they lie on one line. The result
/// is in `a`, and scratch memory there is given back.
export Plane.Through(a: &Arena, p: &Point, q: &Point, r: &Point): OutOfMemory!?Plane from a {
    var scratch := try a.Sub()
    defer scratch.Free()
    exp := math.Min(p.exp, math.Min(q.exp, r.exp))
    u := try Way(&scratch, p, q, exp)
    v := try Way(&scratch, p, r, exp)
    return try KeepPlane(a, &scratch, &try u.Cross(&scratch, &v), p, exp)
}

/// The plane through two points that holds the direction of an axis. Seen from
/// the tip of the axis it is the line from `p` to `q`, with the positive side on
/// the left. Cutting an edge with it finds where two edges in a common plane
/// meet. None when both points are in one place in this view. The result is in
/// `a`, and scratch memory there is given back.
export Plane.Along(a: &Arena, axis: Axis, p: &Point, q: &Point): OutOfMemory!?Plane from a {
    var scratch := try a.Sub()
    defer scratch.Free()
    exp := math.Min(p.exp, q.exp)
    way := try Way(&scratch, p, q, exp)
    tip := Whole3(
        x: try big.FromI64(&scratch, if axis == Axis.X { 1 } else { 0 }),
        y: try big.FromI64(&scratch, if axis == Axis.Y { 1 } else { 0 }),
        z: try big.FromI64(&scratch, if axis == Axis.Z { 1 } else { 0 }),
    )
    return try KeepPlane(a, &scratch, &try tip.Cross(&scratch, &way), p, exp)
}

// The plane through `p` with this normal, or none for a normal of zero.
KeepPlane(
    a: &Arena,
    scratch: &Arena,
    normal: &Whole3,
    p: &Point,
    exp: int,
): OutOfMemory!?Plane from a {
    if normal.x.Sign() == 0 && normal.y.Sign() == 0 && normal.z.Sign() == 0 {
        return none
    }
    all := try normal.Scale(scratch, &p.Part(Below))
    level := try (try normal.Dot(scratch, &try p.Whole(scratch, exp))).Neg(scratch)
    parts := [&all.x, &all.y, &all.z, &level]
    kept := try KeepWhole(a, parts)
    var out := Plane(
        words: kept.words,
        ends: kept.ends,
        negative: [false; 4],
        exp,
        normal: Splat(0.0),
        through: p.near,
    )
    for i in 0..4 {
        out.negative[i] = parts[i].Sign() < 0
    }
    size := math.Max(all.x.BitLen(), math.Max(all.y.BitLen(), all.z.BitLen()))
    one := try big.FromI64(scratch, 1)
    out.normal = V3(
        try Quotient(scratch, &all.x, &one, -size),
        try Quotient(scratch, &all.y, &one, -size),
        try Quotient(scratch, &all.z, &one, -size),
    )
    return some(out)
}

Plane.Part(&self, i: int): big.Int from self.words {
    begin := if i == 0 { 0 } else { self.ends[i - 1] }
    return big.FromWords(self.words[begin..self.ends[i]], self.negative[i])
}

Plane.Normal(&self): Whole3 from self.words {
    return Whole3(x: self.Part(0), y: self.Part(1), z: self.Part(2))
}

// D in units of 2^exp, which is at most the unit of the plane.
Plane.Level(&self, a: &Arena, exp: int): OutOfMemory!big.Int from a {
    return try self.Part(3).Shl(a, self.exp - exp)
}

// How far a point lies on the positive side, times the denominator of the point
// and the length of the normal, both above zero. The unit is 2^exp.
Plane.Height(&self, a: &Arena, p: &Point, exp: int): OutOfMemory!big.Int from a {
    across := try self.Normal().Dot(a, &try p.Whole(a, exp))
    level := try (try self.Level(a, exp)).Mul(a, &p.Part(Below))
    return try across.Add(a, &level)
}

/// The place where the line through `p` and `q` meets this plane, also beyond
/// both. None when the line is parallel to the plane or lies in it. The result is
/// in `a`, and scratch memory there is given back.
export Plane.Cut(&self, a: &Arena, p: &Point, q: &Point): OutOfMemory!?Point from a {
    var scratch := try a.Sub()
    defer scratch.Free()
    exp := math.Min(self.exp, math.Min(p.exp, q.exp))
    // Each point weighed with the height of the other one, so that the heights
    // cancel in the sum.
    of_p := try self.Height(&scratch, q, exp)
    of_q := try self.Height(&scratch, p, exp)
    from := try (try p.Whole(&scratch, exp)).Scale(&scratch, &of_p)
    to := try (try q.Whole(&scratch, exp)).Scale(&scratch, &of_q)
    all := try from.Sub(&scratch, &to)
    below := try Minor2(&scratch, &of_p, &p.Part(Below), &of_q, &q.Part(Below))
    if below.Sign() == 0 {
        return none
    }
    return some(try RoundPoint(a, &scratch, [&all.x, &all.y, &all.z, &below], exp))
}

/// The one place that three planes share. None when they share none or more than
/// one. The result is in `a`, and scratch memory there is given back.
export Plane.Meet(&self, a: &Arena, second: &Plane, third: &Plane): OutOfMemory!?Point from a {
    var scratch := try a.Sub()
    defer scratch.Free()
    exp := math.Min(self.exp, math.Min(second.exp, third.exp))
    [l, m, n] := [self.Normal(), second.Normal(), third.Normal()]
    by_first := try m.Cross(&scratch, &n)
    below := try l.Dot(&scratch, &by_first)
    if below.Sign() == 0 {
        return none
    }
    x := try by_first.Scale(&scratch, &try self.Level(&scratch, exp))
    y := try (try n.Cross(&scratch, &l)).Scale(&scratch, &try second.Level(&scratch, exp))
    z := try (try l.Cross(&scratch, &m)).Scale(&scratch, &try third.Level(&scratch, exp))
    // The sum of the three belongs to a denominator of the other sign.
    over := try below.Neg(&scratch)
    all := Whole3(
        x: try (try x.x.Add(&scratch, &y.x)).Add(&scratch, &z.x),
        y: try (try x.y.Add(&scratch, &y.y)).Add(&scratch, &z.y),
        z: try (try x.z.Add(&scratch, &y.z)).Add(&scratch, &z.z),
    )
    return some(try RoundPoint(a, &scratch, [&all.x, &all.y, &all.z, &over], exp))
}
