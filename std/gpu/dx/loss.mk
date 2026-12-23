// Why: a lost device is rare on a healthy PC, so the tests have to make one.
//
// What: Device.SimulateRemoval and Device.SimulateDeviceLoss.
//
// How: ID3D12Device5::RemoveDevice, which gives the state that a driver
// reset or an adapter taken out gives.

import c.d3d12
import std.raw

/// Triggers ID3D12Device5::RemoveDevice on this device, for device-loss tests:
/// the next question whether work is done finds the loss.
export Device.SimulateRemoval(mut self) {
    if Target.os != Os.Windows || raw.IsNull(self.dev) {
        return
    }
    unsafe "QueryInterface for ID3D12Device5 on live ID3D12Device" {
        // A software adapter goes on with its work after the removal, in memory
        // that Close frees. Without an event the call returns when it is done.
        _ = (*self.fence).SetEventOnCompletion(self.last_submitted, raw.Null[void]())
        var d5_ptr: *void = raw.Null[void]()
        if (*self.dev).QueryInterface(
            raw.Of(&d3d12.IidID3D12Device5),
            raw.OfMut(mut d5_ptr),
        ) >= 0 && !raw.IsNull(d5_ptr) {
            d5 := raw.PtrCast[void, d3d12.ID3D12Device5](d5_ptr)
            (*d5).RemoveDevice()
            _ = (*d5).Release()
        }
    }
}

/// As SimulateRemoval, and every later call fails.
export Device.SimulateDeviceLoss(mut self) {
    self.SimulateRemoval()
    self.lost = true
    self.loss_reason = ErrKind.DeviceLostRemoved
}
