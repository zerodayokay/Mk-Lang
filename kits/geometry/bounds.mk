// Why: culling and ray queries need the extent of placed objects.
// What: Bounds, a closed axis-aligned box, and its image under an Affine.
// How: reversed ends mark an empty box, which unions skip. NaN persists, which
// keeps a bad vertex from passing unnoticed.

import std.math

/// A closed axis-aligned box from `lo` to `hi`. Pass both ends to Ray.Box.
/// A single point is a box. A box with a reversed axis holds nothing.
export struct Bounds {
    export lo: Vec3
    export hi: Vec3
}

/// The box that holds nothing, the start for Include and Union. Ray.Box
/// misses it. O(1), no allocation.
export nosuspend noalloc Bounds.Empty(): Bounds {
    return Bounds(lo: Splat(math.Inf), hi: Splat(-math.Inf))
}

/// The smallest box around this one and `p`. A NaN coordinate stays in the
/// result, which IsEmpty then reports. O(1), no allocation.
export nosuspend noalloc Bounds.Include(self, p: Vec3): Bounds {
    return self.Union(Bounds(lo: p, hi: p))
}

/// The smallest box around both. A box with a reversed axis adds nothing. A
/// NaN end stays in the result, which IsEmpty then reports. O(1), no
/// allocation.
export nosuspend noalloc Bounds.Union(self, o: Bounds): Bounds {
    if self.IsReversed() {
        return o
    }
    if o.IsReversed() {
        return self
    }
    return Bounds(
        lo: V3(Least(self.lo.x, o.lo.x), Least(self.lo.y, o.lo.y), Least(self.lo.z, o.lo.z)),
        hi: V3(Most(self.hi.x, o.hi.x), Most(self.hi.y, o.hi.y), Most(self.hi.z, o.hi.z)),
    )
}

/// Whether the box holds no point, because an axis is reversed or an end is
/// NaN. O(1), no allocation.
export nosuspend noalloc Bounds.IsEmpty(self): bool {
    return !(self.lo.x <= self.hi.x && self.lo.y <= self.hi.y && self.lo.z <= self.hi.z)
}

/// The midpoint, inside the box. Returns none for an empty box or a
/// non-finite end. O(1), no allocation.
export nosuspend noalloc Bounds.Center(self): ?Vec3 {
    if !self.IsSolid() {
        return none
    }
    return some(V3(
        Middle(self.lo.x, self.hi.x),
        Middle(self.lo.y, self.hi.y),
        Middle(self.lo.z, self.hi.z),
    ))
}

/// The full size hi - lo along each axis, infinite where it does not fit in
/// f64. Returns none for an empty box or a non-finite end. O(1), no allocation.
export nosuspend noalloc Bounds.Extent(self): ?Vec3 {
    return if self.IsSolid() { some(self.hi.Sub(self.lo)) } else { none }
}

/// The box of the transformed box: exactly the box of its eight corners as
/// Point computes them. It holds Point(p) for every p inside `b`, rounding
/// included, unless a sum overflows on the way. An empty box stays empty. NaN
/// persists, and an infinite end can give NaN. O(1), no allocation.
export nosuspend noalloc Affine.Bounds(&self, b: Bounds): Bounds {
    if b.IsReversed() {
        return Bounds.Empty()
    }
    // A negative coefficient takes its least product from the upper end.
    // Rounded sums keep the order of their terms, so no corner lies outside.
    x := self.Row(0)
    y := self.Row(1)
    z := self.Row(2)
    return Bounds(
        lo: V3(
            RowTimes(x, Corner(x, b.lo, b.hi), self.m[3]),
            RowTimes(y, Corner(y, b.lo, b.hi), self.m[7]),
            RowTimes(z, Corner(z, b.lo, b.hi), self.m[11]),
        ),
        hi: V3(
            RowTimes(x, Corner(x, b.hi, b.lo), self.m[3]),
            RowTimes(y, Corner(y, b.hi, b.lo), self.m[7]),
            RowTimes(z, Corner(z, b.hi, b.lo), self.m[11]),
        ),
    )
}

// Unlike IsEmpty, false for NaN, so that Union does not drop a bad box.
Bounds.IsReversed(self): bool {
    return self.lo.x > self.hi.x || self.lo.y > self.hi.y || self.lo.z > self.hi.z
}

Bounds.IsSolid(self): bool {
    return !self.IsEmpty() && self.lo.IsFinite() && self.hi.IsFinite()
}

// Lesser and Greater keep only a NaN on the left. These keep both.
Least(a: f64, b: f64): f64 {
    return if math.IsNan(b) { b } else { Lesser(a, b) }
}

Most(a: f64, b: f64): f64 {
    return if math.IsNan(b) { b } else { Greater(a, b) }
}

Middle(a: f64, b: f64): f64 {
    sum := a + b
    return if math.IsFinite(sum) { 0.5 * sum } else { 0.5 * a + 0.5 * b }
}

Corner(row: Vec3, plus: Vec3, minus: Vec3): Vec3 {
    return V3(
        if row.x < 0.0 { minus.x } else { plus.x },
        if row.y < 0.0 { minus.y } else { plus.y },
        if row.z < 0.0 { minus.z } else { plus.z },
    )
}
