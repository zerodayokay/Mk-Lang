// Why: matrix order and byte offsets must survive the CPU to shader boundary.
// What: axes, inverse transforms, projection endpoints and packed constants.
// How: use asymmetric values and compare both floats and bytes independently.

import std.binary
import std.math

Close(v: f32, want: f32) {
    Assert(math.Abs(f64(v) - f64(want)) < 2e-5)
}

CheckIdentity(m: Mat4) {
    for i in 0..16 {
        Close(m.m[i], if i % 5 == 0 { 1.0 } else { 0.0 })
    }
}

test "Geometry column vectors apply the rightmost matrix first" {
    v := V3(1.0, 2.0, 3.0)
    m := Translate(10.0, 20.0, 30.0).Mul(RotateY(90.0).Mul(Scale(2.0, 3.0, 4.0)))
    p := m.Point(v).Must()
    d := m.Direction(v)
    Close(p.x, 22.0)
    Close(p.y, 26.0)
    Close(p.z, 28.0)
    Close(d.x, 12.0)
    Close(d.y, 6.0)
    Close(d.z, -2.0)
    Close(RotateX(90.0).Direction(v).y, -3.0)
    Close(RotateZ(90.0).Direction(v).y, 1.0)
    inv := m.Inverse().Must()
    CheckIdentity(inv.Mul(m))
    CheckIdentity(m.Mul(inv))
    Assert(m.m[3] == 10.0 && m.m[7] == 20.0 && m.m[11] == 30.0 && m.m[15] == 1.0)
}

test "Geometry inversion pivots and rejects dependent rows or overflowing results" {
    permutation := Mat4(m: [
        0.0, 2.0, 0.0, 0.0,
        0.0, 0.0, 3.0, 0.0,
        4.0, 0.0, 0.0, 0.0,
        0.0, 0.0, 0.0, 1.0,
    ])
    CheckIdentity(permutation.Inverse().Must().Mul(permutation))
    var singular := Identity()
    singular.m[4] = 2.0
    singular.m[5] = 0.0
    Assert(singular.Inverse().IsNone())
    Assert(Scale(0.0, 1.0, 1.0).Inverse().IsNone())
    Assert(Scale(f32.FromBits(1), 1.0, 1.0).Inverse().IsNone())
    Assert(Scale(f32.FromBits(0x7F800000), 1.0, 1.0).Inverse().IsNone())
}

test "Geometry depth runs from zero to one looking down negative Z" {
    origin := V3(0.0, 0.0, 0.0)
    p := Perspective(90.0, 2.0, 1.0, 9.0).Must()
    near := p.Point(V3(2.0, 1.0, -1.0)).Must()
    Close(near.x, 1.0)
    Close(near.y, 1.0)
    Close(near.z, 0.0)
    Close(p.Point(V3(0.0, 0.0, -9.0)).Must().z, 1.0)
    Assert(p.Point(origin).IsNone())
    CheckIdentity(p.Inverse().Must().Mul(p))
    o := Ortho(-3.0, 7.0, -5.0, 9.0, 1.0, 11.0).Must()
    start := o.Point(V3(-3.0, -5.0, -1.0)).Must()
    end := o.Point(V3(7.0, 9.0, -11.0)).Must()
    Close(start.x, -1.0)
    Close(start.y, -1.0)
    Close(start.z, 0.0)
    Close(end.x, 1.0)
    Close(end.y, 1.0)
    Close(end.z, 1.0)
}

test "Geometry collapsed and non-finite views fail before use" {
    zero := V3(0.0, 0.0, 0.0)
    up := V3(0.0, 1.0, 0.0)
    nan := f32.FromBits(0x7FC00000)
    Assert(LookAt(zero, zero, up).IsNone())
    Assert(LookAt(zero, up, up).IsNone())
    Assert(LookAt(up, zero, V3(nan, 0.0, 0.0)).IsNone())
    Assert(Perspective(0.0, 1.0, 0.5, 5.0).IsNone())
    Assert(Perspective(180.0, 1.0, 0.5, 5.0).IsNone())
    Assert(Perspective(45.0, 0.0, 0.5, 5.0).IsNone())
    Assert(Perspective(45.0, 1.0, 5.0, 5.0).IsNone())
    Assert(Perspective(45.0, 1.0, 0.0, 5.0).IsNone())
    Assert(Perspective(45.0, 1.0, 1.0, nan).IsNone())
    Assert(Ortho(1.0, 1.0, -1.0, 1.0, 1.0, 2.0).IsNone())
    Assert(Ortho(1.0, 2.0, -1.0, -2.0, 1.0, 2.0).IsNone())
    Assert(Ortho(1.0, 2.0, -1.0, 1.0, 5.0, 2.0).IsNone())
    Close(V3(f32.FromBits(1), 0.0, 0.0).Unit().x, 1.0)
    Close(V3(0.0, 0.0, -3e38).Unit().z, -1.0)
    Assert(zero.Unit().Dot(up) == 0.0)
}

test "Geometry packed uniforms preserve bit patterns at unaligned offsets" {
    Assert(SizeOf[Vec3]() == 12 && SizeOf[Vec4]() == 16 && SizeOf[Mat4]() == 64)
    var dst: [82]u8 = [0xA5; 82]
    m := Translate(2.0, -4.0, 8.0)
    v := V4(-0.0, f32.FromBits(1), f32.FromBits(0x7FC00123), 1.0)
    m.Put(mut dst[..], 1).Must()
    v.Put(mut dst[..], 65).Must()
    Assert(dst[0] == 0xA5 && dst[81] == 0xA5)
    for i in 0..16 {
        Assert(binary.Little.U32(dst[..], 1 + i * 4).Must() == m.m[i].Bits())
    }
    Assert(dst[13] == 0 && dst[14] == 0 && dst[15] == 0 && dst[16] == 0x40)
    Assert(dst[68] == 0x80 && dst[69] == 1 && dst[73] == 0x23 && dst[74] == 1)
    Assert(dst[75] == 0xC0 && dst[76] == 0x7F && dst[79] == 0x80 && dst[80] == 0x3F)
}

test "Geometry failed uniform writes preserve every byte" {
    var dst: [64]u8 = [0xA5; 64]
    offsets: [5]int = [-9223372036854775808, -1, 1, 64, 9223372036854775807]
    var errors := 0
    for at in offsets {
        Identity().Put(mut dst[..], at) else e {
            match e {
                binary.Bounds(offset, needed, remaining) {
                    Assert(offset == at && needed == 64 && remaining == (if at == 1 { 63 } else { 0 }))
                    errors += 1
                }
            }
        }
        V4(1.0, 2.0, 3.0, 4.0).Put(mut dst[..16], at) else e {
            match e {
                binary.Bounds(offset, needed, remaining) {
                    Assert(offset == at && needed == 16 && remaining == (if at == 1 { 15 } else { 0 }))
                    errors += 1
                }
            }
        }
    }
    Assert(errors == 10)
    for b in dst {
        Assert(b == 0xA5)
    }
}
