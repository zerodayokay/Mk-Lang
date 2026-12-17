// Why: the endpoint creates a server connection while it holds its state
// lock, where it must not abandon one (abandoning locks that state again),
// so the heap box that queues the connection has to exist before the
// connection does.
//
// What: QueuedConnRoom, an allocated empty box for one QConn: Reserve, Fill
// (cannot fail; gives the QueuedConn) and Release.
//
// How: one block sized and aligned for QConn, the block QueuedConn.Pack
// allocates, so QueuedConn.Unpack frees it as usual.

import std.core
import std.raw

// An empty heap box for one QConn, reserved on owner.
linear struct QueuedConnRoom {
    ptr: *u8
    owner: *Alloc
}

// Allocates room for one QConn on h. O(1) plus one allocation.
QueuedConnRoom.Reserve(h: &Heap): OutOfMemory!QueuedConnRoom {
    a := h.Alloc()
    buf := core.AllocBytes(a, core.SizeOfT[QConn](), core.AlignOfT[QConn]())
    if raw.IsNull(buf) {
        fail OutOfMemory
    }
    return QueuedConnRoom(ptr: buf, owner: raw.Of(a))
}

// Moves q into the room. O(size of QConn); allocates nothing.
QueuedConnRoom.Fill(self, q: QConn): QueuedConn {
    QueuedConnRoom(ptr, owner) := self
    unsafe "ptr is a block Reserve allocated, sized and aligned for one QConn, holding none" {
        p := raw.PtrCast[u8, QConn](ptr)
        raw.Write(p, q)
        return QueuedConn(ptr: p, owner)
    }
}

// Frees the room, which holds no QConn, back to h. O(1).
QueuedConnRoom.Release(self, h: &Heap) {
    QueuedConnRoom(ptr, ..) := self
    unsafe "ptr is a block Reserve allocated on h, holding no value" {
        core.FreeBytes(h.Alloc(), ptr, core.SizeOfT[QConn](), core.AlignOfT[QConn]())
    }
}
