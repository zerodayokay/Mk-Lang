// Why: clipboard access and monitor queries must run synchronously against OS
// resources owned by the platform window thread without blocking a canceled
// caller or risking use-after-free when a request is canceled mid-flight.
// What: RpcPacket, RpcLock queue, SubmitWindowRpc and DrainRpcRequests.
// How: each RPC allocates a ref-counted RpcPacket (refs = 2) on the process heap,
// which either thread may free into, carrying a WindowRec ref; the caller waits on done_waker (returning Canceled immediately
// without freeing early) and whichever side drops the last ref frees it.

import std.atomic
import std.core
import std.raw
import std.rt
import std.runtime

const RpcGetClipboard: u32 = 1
const RpcSetClipboard: u32 = 2
const RpcMonitorInfo: u32 = 3

const RpcErrNone: u32 = 0
const RpcErrClosed: u32 = 1
const RpcErrOs: u32 = 2
const RpcErrOutOfMemory: u32 = 3
const RpcErrUnsupported: u32 = 4

// WaitSentinel marks an unused slot or terminal RPC link.
struct RpcList {
    head: uint
    tail: uint
}

var RpcQueueLock: atomic.Spin[RpcList] = atomic.Spin[RpcList].New(RpcList(head: 0, tail: 0))

struct RpcPacket {
    next: uint
    refs: atomic.Atomic[u32]
    rec_addr: uint
    op: u32
    done: atomic.Atomic[u32]
    done_waker: runtime.Waker
    err_kind: u32
    os_code: i64
    in_ptr: *u8
    in_len: int
    out_ptr: *u8
    out_len: int
    mon: MonitorInfo
}

// WakeWindowThread is implemented in thread.mk to notify the platform window thread.

// NewRpcPacket allocates a ref-counted RPC packet with refs = 2 and retains a WindowRec ref.
NewRpcPacket(rec_addr: uint, op: u32, in_text: str): OutOfMemory!uint {
    heap := rt.ProcessHeap()
    var in_ptr: *u8 = raw.Null[u8]()
    var in_len := 0
    if op == RpcSetClipboard {
        src := in_text.AsBytes()
        in_len = src.Len()
        unsafe "allocate NUL-terminated UTF-8 input copy from the process heap" {
            in_ptr = heap.Alloc().Bytes(in_len + 1, 1)
            if raw.IsNull(in_ptr) {
                fail OutOfMemory
            }
            dst := raw.SliceMut(in_ptr, in_len + 1)
            for i in 0..in_len {
                dst[i] = src[i]
            }
            dst[in_len] = 0
        }
    }
    var ptr: *u8 = raw.Null[u8]()
    unsafe "allocate RpcPacket from the process heap" {
        ptr = heap.Alloc().Bytes(SizeOf[RpcPacket](), AlignOf[RpcPacket]())
        if raw.IsNull(ptr) {
            if !raw.IsNull(in_ptr) {
                heap.Alloc().FreeBytes(in_ptr, in_len + 1, 1)
            }
            fail OutOfMemory
        }
        p := raw.PtrCast[u8, RpcPacket](ptr)
        r := raw.FromAddr[WindowRec](rec_addr)
        _ = (*r).refs.FetchAdd(1, atomic.AcqRel)
        raw.Write(p, RpcPacket(
            refs: atomic.Atomic[u32].New(2),
            rec_addr,
            op,
            done_waker: runtime.Waker.New(),
            err_kind: RpcErrNone,
            in_ptr,
            in_len,
            mon: MonitorInfo(dpi: 96, scale: 1.0, refresh_hz: 60, width: 0, height: 0),
            ..zero
        ))
        return raw.Addr(p)
    }
}

// ReleaseRpcPacket drops one reference and frees buffers plus the packet at zero.
ReleaseRpcPacket(addr: uint) {
    if addr == 0 {
        return
    }
    unsafe "addr points to a live RpcPacket with refs >= 1" {
        p := raw.FromAddr[RpcPacket](addr)
        if (*p).refs.FetchSub(1, atomic.AcqRel) == 1 {
            h := rt.ProcessHeap()
            if !raw.IsNull((*p).in_ptr) {
                h.Alloc().FreeBytes((*p).in_ptr, (*p).in_len + 1, 1)
            }
            if !raw.IsNull((*p).out_ptr) && (*p).out_len > 0 {
                h.Alloc().FreeBytes((*p).out_ptr, (*p).out_len, 1)
            }
            h.Alloc().FreeBytes(
                raw.PtrCast[RpcPacket, u8](p),
                SizeOf[RpcPacket](),
                AlignOf[RpcPacket](),
            )
        }
    }
}

// PushRpcPacket appends an initialized RpcPacket onto RpcQueueLock and wakes the thread.
PushRpcPacket(addr: uint) {
    var g := RpcQueueLock.Lock()
    q := g.Mut()
    unsafe "addr points to a live unqueued RpcPacket" {
        p := raw.FromAddr[RpcPacket](addr)
        (*p).next = 0
        if q.tail == 0 {
            q.head = addr
            q.tail = addr
        } else {
            tail_p := raw.FromAddr[RpcPacket](q.tail)
            (*tail_p).next = addr
            q.tail = addr
        }
    }
    g.Unlock()
    WakeWindowThread()
}

// PopRpcPacket removes and returns the oldest queued RpcPacket address, or 0.
PopRpcPacket(): uint {
    var g := RpcQueueLock.Lock()
    q := g.Mut()
    if q.head == 0 {
        g.Unlock()
        return 0
    }
    addr := q.head
    unsafe "addr points to a live queued RpcPacket" {
        p := raw.FromAddr[RpcPacket](addr)
        next := (*p).next
        q.head = next
        if next == 0 {
            q.tail = 0
        }
        (*p).next = 0
    }
    g.Unlock()
    return addr
}

// MapRpcError turns a completed failed RpcPacket into the matching std.window Error.
MapRpcError(err_kind: u32, os_code: i64): Error!void {
    if err_kind == RpcErrNone {
        return
    }
    if err_kind == RpcErrClosed {
        fail Closed
    }
    if err_kind == RpcErrOutOfMemory {
        fail OutOfMemory
    }
    if err_kind == RpcErrUnsupported {
        fail Unsupported
    }
    fail Os(code: os_code)
}

// WaitRpcPacket submits pkt_addr and waits until completion or cancellation.
WaitRpcPacket(pkt_addr: uint, io: Io): Error!void {
    PushRpcPacket(pkt_addr)
    unsafe "pkt_addr holds caller reference until ReleaseRpcPacket" {
        p := raw.FromAddr[RpcPacket](pkt_addr)
        for (*p).done.Load(atomic.Acquire) == 0 {
            (*p).done_waker.Wait(io) else {
                ReleaseRpcPacket(pkt_addr)
                fail Canceled
            }
        }
    }
}

// DrainRpcRequests runs all queued RPC operations on the platform window thread.
DrainRpcRequests() {
    for {
        pkt_addr := PopRpcPacket()
        if pkt_addr == 0 {
            break
        }
        unsafe "pkt_addr holds thread ref and rec_addr ref until release below" {
            p := raw.FromAddr[RpcPacket](pkt_addr)
            r := raw.FromAddr[WindowRec]((*p).rec_addr)
            if Target.os == core.Os.Windows {
                ExecuteWinRpc(r, p)
            } else if UnixWindowTarget() {
                ExecuteUnixRpc(r, p)
            } else {
                (*p).err_kind = RpcErrUnsupported
            }
            rec_addr := (*p).rec_addr
            (*p).done.Store(1, atomic.Release)
            (*p).done_waker.Wake()
            ReleaseWindowRecRef(rec_addr)
        }
        ReleaseRpcPacket(pkt_addr)
    }
}
