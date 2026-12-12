// Why: on arm64 macOS a thread's MAP_JIT write mode is counted per thread in
// a table that grows by pages. A window the table cannot record must not
// open: an inner window's Done, a CodeRegion.New or a Decommit on that
// thread would put it back in execute mode under the open outer window.
// What: tests of Edit, EditRange, CodeSlice.Edit, CodeRegion.New and
// Decommit while every slot of the table is held and it cannot grow, run by
// `mk test --std=std.vm`.
// How: HolderCount threads from sys.ThreadStart each hold a write window on
// one code region until the test lets them go, and sys.VmCodeTestGrowFault
// refuses the table's next page. Where code regions are not MAP_JIT (Windows,
// Linux, x86_64 macOS, an arm64 macOS guest without per-thread JIT write
// protection) every window opens as usual, so the same blocks check that the
// switch changes nothing there. The code written is tests_vm.mk's `return v`
// (WriteRet, CallAt).

import std.core
import std.raw
import std.sys

// HolderCount is the number of slots in the table's first page.
const HolderCount: u32 = 64

// Holders is what the holder threads share with the test: the region they
// open windows on and the counters the test waits on.
struct Holders {
    code: sys.VmCode
    // started: holders that have called VmCodeBeginWrite.
    started: raw.Atomic[u32]
    // opened: holders whose VmCodeBeginWrite returned 0.
    opened: raw.Atomic[u32]
    // refused: holders whose VmCodeBeginWrite returned 12 (ENOMEM).
    refused: raw.Atomic[u32]
    // release: 1 once the holders may close their windows and end.
    release: raw.Atomic[u32]
    // ended: holders that have closed their window and are ending.
    ended: raw.Atomic[u32]
}

// HolderRun opens a write window on the shared region, waits for release,
// and closes the window if it opened.
HolderRun(arg: *u8) {
    unsafe "arg is the test's Holders, which outlives every holder: the test waits for ended" {
        h := raw.PtrCast[u8, Holders](arg)
        e := sys.VmCodeBeginWrite(&(*h).code)
        if e == 0 {
            _ = (*h).opened.Add(1)
        }
        if e == 12 {
            _ = (*h).refused.Add(1)
        }
        // Edge: seq_cst; the test reads opened and refused after started.
        _ = (*h).started.Add(1)
        for (*h).release.Load() == 0 {
            sys.ThreadYield()
        }
        if e == 0 {
            sys.VmCodeEndWrite(&(*h).code)
        }
        _ = (*h).ended.Add(1)
    }
}

// NewHolders makes the holders' region, one committed page.
NewHolders(): Holders {
    ps := sys.PageSize()
    return Holders(code: sys.VmCodeNew(ps, ps, true), started: raw.Atomic[u32].New(0), opened: raw.Atomic[u32].New(0), refused: raw.Atomic[u32].New(0), release: raw.Atomic[u32].New(0), ended: raw.Atomic[u32].New(0))
}

// HoldersJit is whether h's region is arm64 macOS's MAP_JIT, whose write mode
// the table counts per thread: the target keeps the table (the switch says
// so) and the region's windows change no page protection.
HoldersJit(h: &Holders): bool {
    return sys.VmCodeTestGrowFault(false) && h.code.err == 0 && !sys.VmCodePerPage(&h.code)
}

// StartHolders starts HolderCount holders on h and waits until each has
// tried to open its window.
StartHolders(h: &Holders) {
    unsafe "each holder gets h's address; EndHolders waits for every holder before h goes" {
        arg := raw.PtrCast[Holders, u8](raw.Of(h))
        for _ in 0..HolderCount {
            Assert(sys.ThreadStart(HolderRun, arg, 1 << 16).err == core.SysErr.None)
        }
    }
    for h.started.Load() < HolderCount {
        sys.ThreadYield()
    }
}

// EndHolders lets the holders close their windows, waits for them all if
// they were started, and frees their region.
EndHolders(h: &Holders, started: bool) {
    if started {
        h.release.Store(1)
        for h.ended.Load() < HolderCount {
            sys.ThreadYield()
        }
    }
    if h.code.err == 0 {
        sys.VmCodeFree(&h.code, sys.PageSize())
    }
}

// EditCode is the OS code Edit of c fails with, -1 for an error that is not
// Os, or 0 after writing `return v` at 0 and closing the window.
EditCode(c: mut CodeRegion, v: u8): i64 {
    var w := c.Edit() else e {
        return OsCode(e)
    }
    WriteRet(w.Bytes(), 0, v)
    w.Flush(0, RetLen())
    w.Done()
    return 0
}

// EditRangeCode is EditCode through EditRange over the first page.
EditRangeCode(c: mut CodeRegion, v: u8): i64 {
    var w := c.EditRange(0, PageSize()) else e {
        return OsCode(e)
    }
    WriteRet(w.Bytes(), 0, v)
    w.Flush(0, RetLen())
    w.Done()
    return 0
}

// SliceEditCode is EditCode through a CodeSlice of the first page.
SliceEditCode(c: &CodeRegion, v: u8): i64 {
    var s := c.Split(0, PageSize()) else e {
        return OsCode(e)
    }
    var w := s.Edit() else e {
        s.Done()
        return OsCode(e)
    }
    WriteRet(w.Bytes(), 0, v)
    w.Flush(0, RetLen())
    w.Done()
    s.Done()
    return 0
}

test "VM a thread the full JIT write table cannot record gets Os(12) from Edit, EditRange and CodeSlice.Edit, and stays in execute mode" {
    ps := PageSize()
    var a := CodeRegion.New(ps) else {
        Assert(false)
        return
    }
    var b := CodeRegion.New(2 * ps) else {
        a.Release()
        Assert(false)
        return
    }
    Assert(EditCode(mut a, 4) == 0)
    var h := NewHolders()
    Assert(h.code.err == 0)
    jit := HoldersJit(&h)
    StartHolders(&h)
    Assert(h.opened.Load() == HolderCount)
    // Where the table is not used the switch changes nothing: want is 0.
    want: i64 = if jit { 12 } else { 0 }
    grows := sys.VmCodeTestGrowFault(true)
    Assert(grows == (Target.os == core.Os.Macos && Target.arch == Arch.Arm64))
    Assert(EditCode(mut a, 5) == want)
    Assert(EditRangeCode(mut a, 6) == want)
    Assert(SliceEditCode(&a, 7) == want)
    // The thread is still in execute mode: the code written before runs.
    Assert(CallAt(a.Entry(0)) == if jit { 4 } else { 7 })
    // A Decommit, which zeroes a MAP_JIT page in write mode, needs no slot.
    b.Decommit(ps, ps) else {
        Assert(false)
    }
    b.Commit(ps, ps) else {
        Assert(false)
    }
    // Once the table may grow again, windows open and nest as usual.
    _ = sys.VmCodeTestGrowFault(false)
    Assert(EditCode(mut a, 8) == 0)
    Assert(CallAt(a.Entry(0)) == 8)
    var wa := a.Edit() else {
        b.Release()
        a.Release()
        EndHolders(&h, true)
        Assert(false)
        return
    }
    var wb := b.Edit() else {
        wa.Done()
        b.Release()
        a.Release()
        EndHolders(&h, true)
        Assert(false)
        return
    }
    var bb := wb.Bytes()
    unsafe "the recommitted page of b, read through its open window" {
        Assert(raw.Read(raw.FromAddr[u8](raw.Addr(raw.DataMut(bb)) + Trunc[uint](ps))) == 0)
    }
    WriteRet(bb, 0, 9)
    wb.Flush(0, RetLen())
    wb.Done()
    // wa is still writable after the inner window closed.
    WriteRet(wa.Bytes(), 0, 10)
    wa.Flush(0, RetLen())
    wa.Done()
    Assert(CallAt(a.Entry(0)) == 10)
    Assert(CallAt(b.Entry(0)) == 9)
    b.Release()
    a.Release()
    EndHolders(&h, true)
}

test "VM a thread holding a JIT write window keeps it through nested windows, CodeRegion.New and Decommit while the table is full" {
    ps := PageSize()
    var a := CodeRegion.New(ps) else {
        Assert(false)
        return
    }
    var b := CodeRegion.New(2 * ps) else {
        a.Release()
        Assert(false)
        return
    }
    var h := NewHolders()
    Assert(h.code.err == 0)
    jit := HoldersJit(&h)
    var wa := a.Edit() else {
        b.Release()
        a.Release()
        EndHolders(&h, false)
        Assert(false)
        return
    }
    // This thread holds a slot, so all but one holder find one, and the last
    // cannot grow the table: it is refused instead of writing unrecorded.
    _ = sys.VmCodeTestGrowFault(true)
    StartHolders(&h)
    Assert(h.opened.Load() == if jit { HolderCount - 1 } else { HolderCount })
    Assert(h.refused.Load() == if jit { 1 } else { 0 })
    // A nested window needs no new slot.
    Assert(EditCode(mut b, 11) == 0)
    Assert(EditRangeCode(mut b, 12) == 0)
    Assert(SliceEditCode(&b, 13) == 0)
    // Neither a new region nor a Decommit ends the outer window.
    {
        var d := CodeRegion.New(ps) else {
            wa.Done()
            _ = sys.VmCodeTestGrowFault(false)
            b.Release()
            a.Release()
            EndHolders(&h, true)
            Assert(false)
            return
        }
        defer d.Release()
        b.Decommit(ps, ps) else {
            Assert(false)
        }
        WriteRet(wa.Bytes(), 0, 14)
        wa.Flush(0, RetLen())
        wa.Done()
        _ = sys.VmCodeTestGrowFault(false)
        Assert(CallAt(a.Entry(0)) == 14)
        Assert(CallAt(b.Entry(0)) == 13)
        Assert(EditCode(mut d, 15) == 0)
        Assert(CallAt(d.Entry(0)) == 15)
    }
    b.Release()
    a.Release()
    EndHolders(&h, true)
}
