// Why: a polygon that is not quite flat has no exact plane, but its normal and
// its area are still well defined.
// What: AreaVector, the area and the direction of a closed loop in one vector.
// How: half the sum of cross products around the loop, taken from its first
// point, so that the distance from the origin costs no precision.

/// The area vector of the closed loop through `points`, whose last point joins
/// the first. For a flat loop it is the normal, from whose tip the loop turns
/// counterclockwise, with the enclosed area as its length. A dent counts
/// correctly, and any surface that fills the loop has the same vector. Fewer
/// than three points give zero.
///
/// Each component is within (n + 2) * 2^-53 of its sum of products taken by
/// magnitude, halved, for n up to 2^26 points and besides underflow. The factors
/// are coordinates relative to the first point. They may reach 1e150. Beyond
/// that, or with a point that is not finite, the result need not be finite.
/// O(n), no allocation.
export nosuspend noalloc AreaVector(points: []Vec3): Vec3 {
    var sum := Splat(0.0)
    if points.Len() < 3 {
        return sum
    }
    first := points[0]
    var from := points[1].Sub(first)
    for p in points[2..] {
        to := p.Sub(first)
        sum = sum.Add(from.Cross(to))
        from = to
    }
    return sum.Scale(0.5)
}
