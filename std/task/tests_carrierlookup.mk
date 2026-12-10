// Why: off-slot runtime code (a C callback such as SQLite's mutex hooks, a
// blocking pool job) asks which carrier the calling OS thread runs, and
// pinned carriers take the top carrier indices, so a scan of rt's binding
// table touched all 256 entries on every such call.
// What: RT-CarrierLookup-Threads and RT-CarrierLookup-Rebind, run by the
// scheduler harness and by mk test.
// How: tasks on the shared carriers and on a pinned (Thread) carrier check
// that rt.ActiveCarrierSlot is their own header, and a pool job that it is
// null; a pool thread bound by hand to two spare indices checks the
// bucket hint, the scan behind a stale hint, and null after both unbinds.

import std.core
import std.raw
import std.rt
import std.sys

// ClTasks is the number of tasks RT-CarrierLookup-Threads spreads over the
// shared carriers.
const ClTasks: int = 32

// ClSpinNs is how long each task spins first, so the tasks land on every
// carrier rather than queue on one.
const ClSpinNs: i64 = 2_000_000

// ClSpareA and ClSpareB are carrier indices no carrier of a test process
// holds: shared carriers take the low indices (at most CpuCount) and pinned
// ones the top (from MaxCarriers - 1 down), and a test starts at most a few
// of each, so the middle of the range is free.
const ClSpareA: int = MaxCarriers / 2
const ClSpareB: int = ClSpareA + 1

// ClFakeA and ClFakeB stand in for task headers; ActiveCarrierSlot only
// returns the recorded address and never reads through it.
const ClFakeA: uint = 0x10_0000
const ClFakeB: uint = 0x20_0000

// Rebind's check bits in op.res.value, set on a failing step.
const ClBadUnbound: i64 = 1
const ClBadHintA: i64 = 2
const ClBadHintB: i64 = 4
const ClBadStale: i64 = 8
const ClBadAfter: i64 = 16

// ClOwn reports whether the calling task's carrier lookup is its own
// header, which is also what CurrentSlot finds from the stack.
ClOwn(): bool {
    h := rt.CurrentSlot()
    a := rt.ActiveCarrierSlot()
    return !raw.IsNull(h) && raw.Addr(a) == raw.Addr(h)
}

// ClTask spins ClSpinNs, then counts a failed ClOwn in bad.
ClTask(io: Io, bad: &raw.Atomic[u32]) {
    t0 := BenchNow()
    for BenchNow() - t0 < ClSpinNs {
    }
    if !ClOwn() {
        _ = bad.Add(1)
    }
}

// ClPinned is ClOwn's answer on the pinned carrier: 1 own, 2 not.
var ClPinned: raw.Atomic[u32] = raw.Atomic[u32].New(0)

// ClPinRoot is a Thread's f: it records ClOwn in ClPinned.
ClPinRoot(io: Io) {
    ClPinned.Store(if ClOwn() { 1 } else { 2 })
}

// ClPoolNull is a pool job: op.res.value is 1 when both lookups are null
// on the pool thread, which is bound to no carrier.
ClPoolNull(op: *sys.Op) {
    ok := raw.IsNull(rt.ActiveCarrierSlot()) && raw.IsNull(rt.CurrentSlot())
    unsafe "op is the caller's" {
        (*op).res = sys.OsResult(value: if ok { 1 } else { 0 }, err: core.SysErr.None, os: 0)
    }
}

// ClIs reports whether the calling thread's carrier lookup is the address
// want (0 for null).
ClIs(want: uint): bool {
    return raw.Addr(rt.ActiveCarrierSlot()) == want
}

// ClRebind is a pool job that binds its own thread to ClSpareA, then
// ClSpareB (the bucket hint now names B), unbinds B (the hint is stale and
// the lookup falls back to the scan, which finds A), then unbinds A.
// op.res.value gets the bits of the failed steps. It calls nothing that
// looks up a slot while bound: CurrentSlot would read through the fake
// headers.
ClRebind(op: *sys.Op) {
    var bad: i64 = 0
    if !ClIs(0) {
        bad |= ClBadUnbound
    }
    unsafe "fake headers: ActiveCarrierSlot returns the recorded address and reads nothing through it" {
        rt.BindCarrierThread(ClSpareA)
        rt.SetCarrierSlot(ClSpareA, raw.FromAddr[rt.SlotHeader](ClFakeA))
        if !ClIs(ClFakeA) {
            bad |= ClBadHintA
        }
        rt.BindCarrierThread(ClSpareB)
        rt.SetCarrierSlot(ClSpareB, raw.FromAddr[rt.SlotHeader](ClFakeB))
        if !ClIs(ClFakeB) {
            bad |= ClBadHintB
        }
        rt.UnbindCarrierThread(ClSpareB)
        if !ClIs(ClFakeA) {
            bad |= ClBadStale
        }
        rt.UnbindCarrierThread(ClSpareA)
    }
    if !ClIs(0) {
        bad |= ClBadAfter
    }
    unsafe "op is the caller's" {
        (*op).res = sys.OsResult(value: bad, err: core.SysErr.None, os: 0)
    }
}

// ClPool runs job on the pool and returns op.res.value.
ClPool(job: fn(*sys.Op)): i64 {
    var op := sys.NewOp(0, 0)
    unsafe "op is in this frame until Blocking returns" {
        e := Blocking(job, raw.OfMut(mut op), false)
        Assert(e == core.SysErr.None)
    }
    return op.res.value
}

test "RT-CarrierLookup-Threads a task's carrier lookup is its own header on shared and pinned carriers, null on a pool thread" (sys: &System) {
    bad := raw.Atomic[u32].New(0)
    scope s := sys.io.Scope() {
        for _ in 0..ClTasks {
            s.go ClTask(sys.io, &bad)
        }
    }
    Assert(bad.Load() == 0)
    Assert(ClOwn())
    i := PinThread(ClPinRoot)
    w := PinDone(i)
    unsafe "w is the done word of record i, live until PinJoin below" {
        for (*raw.FromAddr[raw.Atomic[u32]](w)).Load() == 0 {
            _ = WaitWord(raw.FromAddr[u32](w), 0, false)
        }
    }
    PinJoin(i)
    Assert(ClPinned.Load() == 1)
    Assert(ClPool(ClPoolNull) == 1)
}

test "RT-CarrierLookup-Rebind a thread bound to two carriers finds the later by hint, the earlier by scan once the later unbinds, and none after both" {
    Assert(ClPool(ClRebind) == 0)
    Assert(ClOwn())
}
