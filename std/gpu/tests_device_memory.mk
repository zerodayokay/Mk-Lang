// Why: a budget rests on what Device.Memory says, so it must follow every
// buffer and texture, and tell a block that stays from memory that goes back.
//
// What: a stub test, and one device test for each adapter.
//
// How: compares the answer before, with and after a small buffer, a large
// one, a mapped one and a texture.

const Mib: int = 1048576

test "stub memory: the bytes of its buffers, until they are released" (sys: &System) {
    var dev := try OpenStub(sys.heap, DefaultDeviceOptions)
    onerr dev.Abandon(sys.io)
    Assert(dev.Memory().local.used == 0)
    var usage := NoBufferUsage
    usage.copy_dst = true
    b := try dev.NewBuffer(4096, usage, "b")
    onerr b.Close(mut dev)
    Assert(dev.Memory().local.used == 4096 && dev.Memory().local.reserved == 4096)
    Assert(dev.Memory().shared.reserved == 0)
    b.Close(mut dev)
    try dev.WaitIdle(sys.io)
    Assert(dev.Memory().local.used == 0)
    _ = dev.Close(sys.io)
}

test "device memory: blocks stay, large objects give theirs back" (sys: &System) {
    kind := match SelectedKind(sys) {
        some(k) { k }
        none { return }
    }
    var dev := try OpenDeviceForKind(sys.heap, sys.io, kind, DebugMode.Strict)
    defer AssertCleanLeaks(sys, dev)
    var usage := NoBufferUsage
    usage.copy_dst = true
    first := dev.Memory()
    Assert(first.local.used == 0 && first.shared.used == 0)

    small := try dev.NewBuffer(Mib, usage, "small")
    onerr small.Close(mut dev)
    one := dev.Memory()
    Assert(one.local.used >= Mib && one.local.used < 2 * Mib)
    Assert(one.local.reserved >= one.local.used)

    // The second lies in the block of the first.
    second := try dev.NewBuffer(Mib, usage, "second")
    onerr second.Close(mut dev)
    two := dev.Memory()
    Assert(two.local.used == 2 * one.local.used && two.local.reserved == one.local.reserved)

    large := try dev.NewBuffer(80 * Mib, usage, "large")
    onerr large.Close(mut dev)
    three := dev.Memory()
    Assert(three.local.used - two.local.used >= 80 * Mib)
    Assert(three.local.reserved - two.local.reserved == three.local.used - two.local.used)

    var staging := NoBufferUsage
    staging.copy_src = true
    staging.map_write = true
    mapped := try dev.NewBuffer(Mib, staging, "mapped")
    onerr mapped.Close(mut dev)
    four := dev.Memory()
    Assert(four.local.used + four.shared.used >= three.local.used + three.shared.used + Mib)

    var td := DefaultTextureDesc
    td.format = TextureFormat.Rgba8Unorm
    td.width = 4096
    td.height = 4096
    td.usage.sampled = true
    td.usage.copy_dst = true
    picture := try dev.NewTexture(td)
    five := dev.Memory()
    Assert(five.local.used + five.shared.used >= four.local.used + four.shared.used + 64 * Mib)

    small.Close(mut dev)
    second.Close(mut dev)
    large.Close(mut dev)
    mapped.Close(mut dev)
    picture.Close(mut dev)
    try dev.WaitIdle(sys.io)
    last := dev.Memory()
    Assert(last.local.used == 0 && last.shared.used == 0)
    Assert(last.local.reserved >= first.local.reserved)
    Assert(last.local.reserved <= five.local.reserved - 80 * Mib)
}
