// Why: code that recovers from a lost device is only known to be right once
// the loss has been seen where it can happen, and no driver loses a device on
// demand.
//
// What: LossPoint, Device.LoseAt.
//
// How: the point is kept until the call it names, which marks the backend's
// device lost (D3D12 really removes it) and goes on, so the loss is met and
// reported on the path a real one takes. A wait is not told: it finds the
// count of finished submissions past the last one, which is what a removed
// device may report.

/// Where Device.LoseAt loses the device.
export open enum LossPoint {
    /// In the next NewBuffer, NewTexture, NewBottomLevel, NewTopLevel,
    /// NewSharedBuffer or OpenSharedBuffer.
    Allocation
    /// In the next Encoder.Submit, before the GPU gets the commands.
    Submit
    /// In the next WaitIdle, MapRead, MapWrite, ReadTexture or
    /// SharedWriter.Publish: the submissions before it were accepted, their
    /// results never arrive.
    Completion
}

/// For tests: loses the device at the next call at names, once, with
/// LossReason.Removed. From then on every call fails with DeviceLost, as
/// after a real loss, and Close releases the device; Submit may leave the
/// report to the call after it. A later LoseAt moves the point. On D3D12
/// other devices this process has open on the same adapter are lost too.
/// Errors: Invalid(BadUsage) on a device opened with DebugMode.Off. O(1).
export Device.LoseAt(mut self, at: LossPoint): Invalid!void {
    st := self.state.Mut()
    if st.debug == DebugMode.Off {
        fail Invalid(misuse: Misuse.BadUsage, at: -1)
    }
    st.lose_at = some(at)
}

// Loses the device if LoseAt asked for it here. The backend call that follows
// finds it lost.
Device.PassLossPoint(mut self, here: LossPoint) {
    st := self.state.Mut()
    match st.lose_at {
        some(at) {
            if at != here {
                return
            }
        }
        none { return }
    }
    st.lose_at = none
    if here == LossPoint.Completion {
        st.native.Remove()
        return
    }
    match mut st.native {
        .Stub(s) { s.lost = true }
        .Dx(d) { d.SimulateDeviceLoss() }
        .Vk(v) { v.SimulateDeviceLoss() }
    }
}

// Lets the device report more submissions as finished than there were.
Native.Remove(mut self) {
    match mut self {
        .Stub(s) { s.completed_serial = 0xFFFFFFFFFFFFFFFF }
        .Dx(d) { d.SimulateRemoval() }
        .Vk(v) { v.SimulateRemoval() }
    }
}
