// Why: a placement must keep its geometry at any orientation and scale.
// What: arbitrary axes and angles with scales from 2^-128 to 2^127, mirrored
// or not, checked against the properties that define a transform.
// How: read the axis and angle as raw encodings and the rest as small exact
// numbers, so every tolerance is a few rounding errors.

import std.binary
import std.math
import std.testing

const PlacementBytes = 42

// About ninety rounding errors, relative to the size of the exact answer
const Slack: f64 = 1e-14

PlacementInputs(sys: &System, input: []u8) {
    _ = sys
    var bytes: [PlacementBytes]u8 = [0; PlacementBytes]
    for i in 0..PlacementBytes {
        if i < input.Len() {
            bytes[i] = input[i]
        }
    }
    axis := V3(
        f64.FromBits(binary.Little.U64(bytes[..], 0).Must()),
        f64.FromBits(binary.Little.U64(bytes[..], 8).Must()),
        f64.FromBits(binary.Little.U64(bytes[..], 16).Must()),
    )
    degrees := f64.FromBits(binary.Little.U64(bytes[..], 24).Must())
    turn := Quat.Around(axis, degrees) else {
        Assert(!axis.IsFinite() || !math.IsFinite(degrees) || Equal(axis, Splat(0.0)))
        return
    }
    s := V3(
        Factor(bytes[32], bytes[35] & 1),
        Factor(bytes[33], bytes[35] & 2),
        Factor(bytes[34], bytes[35] & 4),
    )
    p := V3(Small(bytes[36]), Small(bytes[37]), Small(bytes[38]))
    m := Affine.New(V3(Small(bytes[39]), Small(bytes[40]), Small(bytes[41])), turn, s)

    Assert(turn.w >= 0.0)
    Assert(math.Abs(turn.Rotate(p).Len() - p.Len()) <= Slack * p.Len())
    Assert(turn.Conjugate().Rotate(turn.Rotate(p)).Sub(p).Len() <= Slack * p.Len())

    // Undo the scale per axis, since the largest one sets the rounding error.
    inv := m.Inverse().Must()
    back := inv.Direction(m.Direction(V3(p.x / s.x, p.y / s.y, p.z / s.z)))
    Assert(V3(back.x * s.x, back.y * s.y, back.z * s.z).Sub(p).Len() <= Slack * p.Len())
    volume := s.x * s.y * s.z
    Assert(math.Abs(m.Det() / volume - 1.0) < Slack)

    if n := m.Normal(p) {
        Assert(math.Abs(n.Len() - 1.0) < Slack)
        for e in [V3(1.0, 0.0, 0.0), V3(0.0, 1.0, 0.0), V3(0.0, 0.0, 1.0)] {
            Assert(math.Abs(n.Dot(m.Direction(p.Cross(e)).Unit())) < Slack)
        }
    } else {
        Assert(Equal(p, Splat(0.0)))
    }

    source := Bounds.Empty().Include(Splat(0.0)).Include(p)
    placed := m.Bounds(source)
    for k in [0.0, 0.3, 0.5, 1.0] {
        grown := placed.Include(m.Point(p.Scale(k)))
        Assert(Equal(grown.lo, placed.lo) && Equal(grown.hi, placed.hi))
    }

    rows := m.Narrow().Must()
    for i in 0..12 {
        Assert(rows[i] == Cast[f32](m.m[i]))
    }
}

Factor(exp: u8, negative: u8): f64 {
    size := math.LdExp(1.0, int(exp) - 128)
    return if negative == 0 { size } else { -size }
}

Small(b: u8): f64 {
    return f64(b) - 128.0
}

test "fuzz_placement" (sys: &System) {
    testing.FuzzSys(sys, PlacementInputs)
}
