// Why: a device that was removed may report every submission as finished. Who
// believes it takes the bytes of an earlier result for the new one.
//
// What: on the stub and on every adapter, each call that learns how far the
// GPU is, as the first to meet such a report: it fails with DeviceLost, and so
// does every call after it.
//
// How: Native.Remove makes the count of finished submissions jump (D3D12 really
// removes the device). The stub's count also goes one past the last
// submission, and back again.

const RemovalWays: int = 5

struct RemovalObjects {
    storage: Buffer
    readback: Buffer
    upload: Buffer
    texture: Texture
}

NewRemovalObjects(dev: mut Device): Error!RemovalObjects {
    storage := try NewStorageBuffer(dev, 256, "storage")
    onerr storage.Close(dev)
    readback := try NewReadbackBuffer(dev, 256, "readback")
    onerr readback.Close(dev)
    var u := NoBufferUsage
    u.map_write = true
    u.copy_src = true
    upload := try dev.NewBuffer(256, u, "upload")
    onerr upload.Close(dev)
    var d := DefaultTextureDesc
    d.format = TextureFormat.Rgba8Unorm
    d.width = 4
    d.height = 4
    d.usage.copy_src = true
    texture := try dev.NewTexture(d)
    return RemovalObjects(storage, readback, upload, texture)
}

RemovalObjects.Close(self, dev: mut Device) {
    RemovalObjects(storage, readback, upload, texture) := self
    storage.Close(dev)
    readback.Close(dev)
    upload.Close(dev)
    texture.Close(dev)
}

// Submits work whose end each way asks for.
SubmitRemovalWork(dev: mut Device, o: &RemovalObjects): Error!void {
    var enc := try dev.Encoder("work")
    onerr enc.Abandon()
    enc.ClearBuffer(&o.storage, 0, 256)
    enc.CopyBuffer(&o.storage, 0, &o.readback, 0, 256)
    enc.CopyBuffer(&o.upload, 0, &o.storage, 0, 256)
    try enc.Submit()
}

// Asks how far the GPU is in one of the ways.
AskRemoved(sys: &System, dev: mut Device, o: &RemovalObjects, way: int): Error!void {
    match way {
        // With an object closed in use, which the encoder would release.
        0 {
            enc := try dev.Encoder("ask")
            enc.Abandon()
        }
        1 { try dev.WaitIdle(sys.io) }
        2 {
            m := try dev.MapRead(sys.io, &o.readback, 0, 256)
            m.Unmap()
        }
        3 {
            m := try dev.MapWrite(sys.io, &o.upload, 0, 256)
            m.Unmap()
        }
        _ {
            _ = try dev.ReadTexture(
                sys.arena,
                sys.io,
                TextureRegion(
                    texture: &o.texture,
                    mip: 0,
                    layer: 0,
                    x: 0,
                    y: 0,
                    aspect: Aspect.All,
                ),
                Extent(width: 4, height: 4, layers: 1),
            )
        }
    }
}

ExpectAllRemoved(sys: &System, dev: mut Device, o: &RemovalObjects, first: int) {
    for i in 0..RemovalWays {
        var lost := false
        AskRemoved(sys, dev, o, (first + i) % RemovalWays) else e {
            lost = IsDeviceLost(e)
        }
        Assert(lost)
    }
}

// The count of finished submissions of the stub.
SetStubFinished(dev: mut Device, serial: u64) {
    match mut dev.state.Mut().native {
        .Stub(s) { s.completed_serial = serial }
        .Dx(..) | .Vk(..) {}
    }
}

test "removal: a count past the last submission is a lost device, whoever asks" (sys: &System) {
    for far in [false, true] {
        for first in 0..RemovalWays {
            var dev := try OpenStub(sys.heap, DefaultDeviceOptions)
            defer {
                Assert(dev.Close(sys.io).native == 0)
            }
            o := try NewRemovalObjects(mut dev)
            defer o.Close(mut dev)
            closed := try NewStorageBuffer(mut dev, 256, "closed")
            ClearWithoutWait(mut dev, &closed, 1) else {
                Assert(false)
            }
            closed.Close(mut dev)
            try SubmitRemovalWork(mut dev, &o)
            live := LiveNative(&dev)
            last := dev.state.Ref().serials.LastSubmitted()
            if far {
                dev.state.Mut().native.Remove()
            } else {
                SetStubFinished(mut dev, last + 1)
            }
            ExpectAllRemoved(sys, mut dev, &o, first)
            // It stays lost whatever it says next, and nothing it said counted.
            SetStubFinished(mut dev, last)
            ExpectAllRemoved(sys, mut dev, &o, first)
            Assert(dev.state.Ref().serials.completed < last)
            Assert(LiveNative(&dev) == live)
        }
    }
}

test "removal: a shared buffer whose reader or writer jumps" (sys: &System) {
    for reader_jumps in [false, true] {
        var a := try OpenSharedStub(sys.heap)
        defer Assert(a.Close(sys.io).native == 0)
        var b := try OpenSharedStub(sys.heap)
        defer Assert(b.Close(sys.io).native == 0)
        (writer: w0, key) := try a.NewSharedBuffer(SharedStubBytes, SharedTestUsage(), "s")
        var w := w0
        defer w.Close(mut a)
        defer key.Close()
        var r := try b.OpenSharedBuffer(&key, "s")
        defer r.Close(mut b)
        _ = try PublishStub(sys, mut a, mut w)
        Assert((try r.Latest(mut b)).Must().number == 1)
        var lost := false
        if reader_jumps {
            b.state.Mut().native.Remove()
            _ = r.Latest(mut b) else e {
                lost = IsDeviceLost(e)
                none
            }
        } else {
            a.state.Mut().native.Remove()
            _ = PublishStub(sys, mut a, mut w) else e {
                lost = IsDeviceLost(e)
                0
            }
            Assert((try r.Latest(mut b)).Must().number == 1)
        }
        Assert(lost)
    }
}

test "device removal: whoever asks first meets it, and everyone after" (sys: &System) {
    kind := match SelectedKind(sys) {
        some(k) { k }
        none { return }
    }
    for first in 0..RemovalWays {
        var dev := try OpenDeviceForKind(sys.heap, sys.io, kind, DebugMode.Validate)
        onerr dev.Abandon(sys.io)
        o := try NewRemovalObjects(mut dev)
        onerr o.Close(mut dev)
        try SubmitRemovalWork(mut dev, &o)
        closed := try NewStorageBuffer(mut dev, 256, "closed")
        ClearWithoutWait(mut dev, &closed, 1) else {
            Assert(false)
        }
        closed.Close(mut dev)
        dev.state.Mut().native.Remove()
        ExpectAllRemoved(sys, mut dev, &o, first)
        o.Close(mut dev)
        vulkan := dev.Backend() == Backend.Vulkan
        l := dev.Close(sys.io)
        Assert(l.native == 0)
        // The work was real, and Close waited for it.
        Assert(!vulkan || l.errors == 0)
    }
}
