// Why: programs open windows and read their input from any task, and keep
// drawing while the user drags or resizes them.
// What: Window and its methods (Open, Close, Poll, Next, Wait, Size, Scale,
// CloseRequested, Held, SetTitle, SetSize, SetFullscreen, SetCursor,
// SetCursorMode, Show, SetImeRect, GetClipboard, SetClipboard, MonitorInfo).
// How: Cell[uint] holds the WindowRec address so Window stays Send and not
// Share; native operations delegate to the platform window thread on supported
// targets. Everything the window thread may free after Close returns comes from
// the process heap, and Poll and Next borrow the window exclusively, so an
// Event's IME text lives until the next Poll, Next or Close.

import std.atomic
import std.core
import std.raw
import std.time

/// A window. Linear: end it with Close. Send, not Share: one task reads its
/// events. It borrows nothing.
export linear struct Window {
    rec: Cell[uint]
}

/// Opens a window on std's window thread (started by the first call).
/// Errors: Unsupported without window support, Os(code), OutOfMemory, Canceled
/// (repeatable: a window made meanwhile is destroyed by the thread).
/// Suspends until the thread answers. Allocates the event ring
/// (events × 32 bytes) and the shared record from the process heap, which
/// the window thread frees once it and the last Surface are done.
export Open(io: Io, o: WindowOptions): Error!Window {
    if !WindowSupported() || !core.IsNative(io) {
        fail Unsupported
    }
    return try OpenWindow(io, o)
}

/// Asks the window thread to destroy the window; the ring and record go
/// once the thread and the last swapchain on it are done. A swapchain may be
/// closed before the window or after it: until then the window is hidden and
/// not destroyed. Never waits, never fails. O(1).
export Window.Close(self) {
    Window(rec: cell) := self
    if !WindowSupported() {
        return
    }
    addr := cell.Load()
    if addr == 0 {
        return
    }
    unsafe "addr points to a live WindowRec pinned by Window's ref" {
        r := raw.FromAddr[WindowRec](addr)
        prev := (*r).alive_claims.FetchSub(1, atomic.AcqRel)
        if prev == 1 {
            EnqueueReq(addr, ReqBitDestroy)
        } else {
            EnqueueReq(addr, ReqBitHide)
        }
    }
    ReleaseWindowRecRef(addr)
}

/// The next queued event, or none. The Event borrows the window
/// exclusively: an ImePreedit or ImeCommit text stays valid until the next
/// Poll, Next or Close, which the borrow rules out while the Event lives.
/// O(1); frees the previous IME text, allocates nothing.
export Window.Poll(mut self): ?Event from self {
    addr := self.rec.Load()
    if addr == 0 || !WindowSupported() {
        return none
    }
    unsafe "addr points to a live WindowRec pinned by Window's ref" {
        r := raw.FromAddr[WindowRec](addr)
        if ev := (*r).ring.RingPop() {
            if ev.tag == TagCloseRequested {
                (*r).close_requested.Store(0, atomic.Release)
            }
            return some(Event(at: InstantFromNanos(ev.at_nanos), kind: UnpackWindowEvent(r, ev)))
        }
    }
    return none
}

/// Waits for the next event; the Event borrows the window as Poll's does.
/// Errors: Closed, Canceled (repeatable: nothing taken). Suspends on a
/// Waker.
export Window.Next(mut self, io: Io): Error!Event from self {
    if !WindowSupported() {
        fail Unsupported
    }
    for {
        addr := self.rec.Load()
        if addr == 0 {
            fail Closed
        }
        if ev := self.Poll() {
            return ev
        }
        unsafe "addr points to a live WindowRec pinned by Window's ref" {
            r := raw.FromAddr[WindowRec](addr)
            (*r).event_waker.Wait(io) else fail Canceled
        }
    }
}

/// Waits until an event is queued, taking none. Errors: Closed, Canceled.
export Window.Wait(&self, io: Io): Error!void {
    if !WindowSupported() {
        fail Unsupported
    }
    for {
        addr := self.rec.Load()
        if addr == 0 {
            fail Closed
        }
        unsafe "addr points to a live WindowRec pinned by Window's ref" {
            r := raw.FromAddr[WindowRec](addr)
            if (*r).ring.RingLen() > 0 {
                return
            }
            (*r).event_waker.Wait(io) else fail Canceled
        }
    }
}

/// The client size the thread last saw, in physical pixels. O(1).
export Window.Size(&self): (width: int, height: int) {
    addr := self.rec.Load()
    if addr == 0 || !WindowSupported() {
        return (width: 0, height: 0)
    }
    unsafe "addr points to a live WindowRec pinned by Window's ref" {
        r := raw.FromAddr[WindowRec](addr)
        return (width: (*r).width.Load(atomic.Acquire), height: (*r).height.Load(atomic.Acquire))
    }
}

/// Physical pixels per logical pixel: 1.0 at 96 dpi. O(1).
export Window.Scale(&self): f32 {
    addr := self.rec.Load()
    if addr == 0 || !WindowSupported() {
        return 1.0
    }
    unsafe "addr points to a live WindowRec pinned by Window's ref" {
        r := raw.FromAddr[WindowRec](addr)
        return f32.FromBits((*r).scale_bits.Load(atomic.Acquire))
    }
}

/// Whether a close was requested and not yet seen as an event. O(1).
export Window.CloseRequested(&self): bool {
    addr := self.rec.Load()
    if addr == 0 || !WindowSupported() {
        return false
    }
    unsafe "addr points to a live WindowRec pinned by Window's ref" {
        r := raw.FromAddr[WindowRec](addr)
        return (*r).close_requested.Load(atomic.Acquire) != 0
    }
}

/// The keys and buttons held now, from the bitmap the window thread keeps:
/// the state to resynchronise from after Dropped. O(1): nine atomic loads.
export Window.Held(&self): InputState {
    addr := self.rec.Load()
    if addr == 0 || !WindowSupported() {
        return InputState.New()
    }
    unsafe "addr points to a live WindowRec pinned by Window's ref" {
        r := raw.FromAddr[WindowRec](addr)
        k0 := (*r).held_keys[0].Load(atomic.Acquire)
        k1 := (*r).held_keys[1].Load(atomic.Acquire)
        k2 := (*r).held_keys[2].Load(atomic.Acquire)
        k3 := (*r).held_keys[3].Load(atomic.Acquire)
        btns := (*r).held_buttons.Load(atomic.Acquire)
        return InputState(keys: [k0, k1, k2, k3], buttons: btns)
    }
}

/// Sets the title; the thread applies the newest value. Errors: Closed.
/// Never waits; copies title into the shared record (at most 255 bytes).
export Window.SetTitle(&self, title: str): Error!void {
    if !WindowSupported() {
        fail Unsupported
    }
    addr := self.rec.Load()
    if addr == 0 {
        fail Closed
    }
    unsafe "addr points to a live WindowRec pinned by Window's ref" {
        (*raw.FromAddr[WindowRec](addr)).setters.SetTitle(title)
    }
    EnqueueReq(addr, ReqBitSetters)
}

/// Sets the client size in physical pixels. Errors: Closed. Never waits.
export Window.SetSize(&self, width: int, height: int): Error!void {
    if !WindowSupported() {
        fail Unsupported
    }
    addr := self.rec.Load()
    if addr == 0 {
        fail Closed
    }
    unsafe "addr points to a live WindowRec pinned by Window's ref" {
        (*raw.FromAddr[WindowRec](addr)).setters.SetSize(width, height)
    }
    EnqueueReq(addr, ReqBitSetters)
}

/// Enters or leaves borderless fullscreen. Errors: Closed. Never waits.
export Window.SetFullscreen(&self, f: Fullscreen): Error!void {
    if !WindowSupported() {
        fail Unsupported
    }
    addr := self.rec.Load()
    if addr == 0 {
        fail Closed
    }
    unsafe "addr points to a live WindowRec pinned by Window's ref" {
        (*raw.FromAddr[WindowRec](addr)).setters.SetFullscreen(f)
    }
    EnqueueReq(addr, ReqBitSetters)
}

/// Sets the cursor shape. Errors: Closed. Never waits.
export Window.SetCursor(&self, c: Cursor): Error!void {
    if !WindowSupported() {
        fail Unsupported
    }
    addr := self.rec.Load()
    if addr == 0 {
        fail Closed
    }
    unsafe "addr points to a live WindowRec pinned by Window's ref" {
        (*raw.FromAddr[WindowRec](addr)).setters.SetCursor(c)
    }
    EnqueueReq(addr, ReqBitSetters)
}

/// Shows or hides the cursor over the client area. Errors: Closed.
export Window.SetCursorMode(&self, m: CursorMode): Error!void {
    if !WindowSupported() {
        fail Unsupported
    }
    addr := self.rec.Load()
    if addr == 0 {
        fail Closed
    }
    unsafe "addr points to a live WindowRec pinned by Window's ref" {
        (*raw.FromAddr[WindowRec](addr)).setters.SetCursorMode(m)
    }
    EnqueueReq(addr, ReqBitSetters)
}

/// Shows the window, with the focus if WindowOptions.focus says so, or hides
/// it. Errors: Closed. Never waits.
export Window.Show(&self, visible: bool): Error!void {
    if !WindowSupported() {
        fail Unsupported
    }
    addr := self.rec.Load()
    if addr == 0 {
        fail Closed
    }
    unsafe "addr points to a live WindowRec pinned by Window's ref" {
        (*raw.FromAddr[WindowRec](addr)).setters.SetVisible(visible)
    }
    EnqueueReq(addr, ReqBitSetters)
}

/// Sets the IME cursor/candidate rectangle in client physical pixels. Errors:
/// Unsupported, Closed. Never waits; coalesced on the window thread.
export Window.SetImeRect(&self, x: int, y: int, width: int, height: int): Error!void {
    if !WindowSupported() {
        fail Unsupported
    }
    addr := self.rec.Load()
    if addr == 0 {
        fail Closed
    }
    unsafe "addr points to a live WindowRec pinned by Window's ref" {
        (*raw.FromAddr[WindowRec](addr)).setters.SetImeRect(x, y, width, height)
    }
    EnqueueReq(addr, ReqBitSetters)
}

/// Reads UTF-8 text from the OS clipboard into a, returning "" when empty or
/// non-text. Errors: Unsupported, Closed, OutOfMemory, Canceled, Os(code).
export Window.GetClipboard(&self, a: &Alloc, io: Io): Error!str from a {
    if !WindowSupported() || !core.IsNative(io) {
        fail Unsupported
    }
    try io.Sleep(time.Millis(0))
    addr := self.rec.Load()
    if addr == 0 {
        fail Closed
    }
    pkt_addr := try NewRpcPacket(addr, RpcGetClipboard, "")
    try WaitRpcPacket(pkt_addr, io)
    defer ReleaseRpcPacket(pkt_addr)
    unsafe "pkt_addr holds completed clipboard UTF-8 buffer owned until ReleaseRpcPacket" {
        p := raw.FromAddr[RpcPacket](pkt_addr)
        try MapRpcError((*p).err_kind, (*p).os_code)
        n := (*p).out_len
        if n <= 0 || raw.IsNull((*p).out_ptr) {
            return ""
        }
        out_p := a.Bytes(n, 1)
        if raw.IsNull(out_p) {
            fail OutOfMemory
        }
        src := raw.Slice((*p).out_ptr, n)
        dst := raw.SliceMut(out_p, n)
        for i in 0..n {
            dst[i] = src[i]
        }
        return raw.Str(out_p, n)
    }
}

/// Writes UTF-8 text to the OS clipboard. Errors: Unsupported, Closed,
/// OutOfMemory, Canceled, Os(code).
export Window.SetClipboard(&self, io: Io, text: str): Error!void {
    if !WindowSupported() || !core.IsNative(io) {
        fail Unsupported
    }
    try io.Sleep(time.Millis(0))
    addr := self.rec.Load()
    if addr == 0 {
        fail Closed
    }
    pkt_addr := try NewRpcPacket(addr, RpcSetClipboard, text)
    try WaitRpcPacket(pkt_addr, io)
    defer ReleaseRpcPacket(pkt_addr)
    unsafe "pkt_addr is completed until ReleaseRpcPacket" {
        p := raw.FromAddr[RpcPacket](pkt_addr)
        try MapRpcError((*p).err_kind, (*p).os_code)
    }
}

/// Queries the DPI, scale factor, refresh rate (Hz) and physical pixel mode of
/// the monitor hosting the window. Errors: Unsupported, Closed, OutOfMemory,
/// Canceled, Os(code).
export Window.MonitorInfo(&self, io: Io): Error!MonitorInfo {
    if !WindowSupported() || !core.IsNative(io) {
        fail Unsupported
    }
    try io.Sleep(time.Millis(0))
    addr := self.rec.Load()
    if addr == 0 {
        fail Closed
    }
    pkt_addr := try NewRpcPacket(addr, RpcMonitorInfo, "")
    try WaitRpcPacket(pkt_addr, io)
    defer ReleaseRpcPacket(pkt_addr)
    unsafe "pkt_addr holds completed MonitorInfo until ReleaseRpcPacket" {
        p := raw.FromAddr[RpcPacket](pkt_addr)
        try MapRpcError((*p).err_kind, (*p).os_code)
        return (*p).mon
    }
}
