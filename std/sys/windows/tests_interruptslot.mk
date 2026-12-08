// Why: ThreadInterrupt finds a thread's handle through the entry of the
// thread table that holds its id; the thread may end between the lookup
// and the use, and the entry must not pass to another thread meanwhile, or
// the interrupt cancels a call of a thread nobody named.
//
// What: the block InterruptSlot, which ends a thread inside that window and
// starts another that blocks in a read.
//
// How: test point 15 runs after ThreadInterrupt's second Load of the id,
// before its Load of the handle. There the callback lets the named thread
// return, waits until its id has left the entry, starts a reader thread on
// an empty pipe and waits until the reader is in the table and in its
// read. The reader must stay blocked until a byte is written, and the
// ended thread's id must leave the table.

import std.core
import std.raw

struct IsState {
    // 1 once the named thread runs; xend lets it return.
    xrun: raw.Atomic[u64]
    xend: raw.Atomic[u64]
    xid: raw.Atomic[u64]
    // The named thread's entry index + 1.
    xslot: raw.Atomic[u64]
    // The pipe's read end, the reader's id, 1 once it is about to read.
    rh: raw.Atomic[u64]
    yid: raw.Atomic[u64]
    yin: raw.Atomic[u64]
    // The reader's result: 0 still blocked, 1 Canceled, 2 the byte, 3 other.
    res: raw.Atomic[u64]
    // The callback's runs, and 1 when one of its waits timed out.
    ran: raw.Atomic[u64]
    late: raw.Atomic[u64]
}

var Is: IsState = IsState(xrun: raw.Atomic[u64].New(0), xend: raw.Atomic[u64].New(0), xid: raw.Atomic[u64].New(0),
    xslot: raw.Atomic[u64].New(0), rh: raw.Atomic[u64].New(0), yid: raw.Atomic[u64].New(0), yin: raw.Atomic[u64].New(0),
    res: raw.Atomic[u64].New(0), ran: raw.Atomic[u64].New(0), late: raw.Atomic[u64].New(0))

// IsNamed is the thread the interrupt names: it runs until xend is set.
IsNamed(arg: *u8) {
    Is.xrun.Store(1)
    for Is.xend.Load() == 0 {
        SleepNanos(1_000_000)
    }
}

// IsReader blocks in a read of the empty pipe and records how it ended.
IsReader(arg: *u8) {
    var b: [8]u8 = [0; 8]
    Is.yin.Store(1)
    r := ReadOnce(Trunc[uint](Is.rh.Load()), mut b, -1)
    Is.res.Store(if r.err == core.SysErr.Canceled { 1 } else if r.err == core.SysErr.None && r.value == 1 { 2 } else { 3 })
}

// IsSlotOf is the index of the table entry holding id, -1 for none.
IsSlotOf(id: u32): int {
    for k in 0..MadeSlots {
        if MadeWord(k).Load() == id {
            return k
        }
    }
    return -1
}

// IsWindow is point 15's callback: inside ThreadInterrupt's window it ends
// the named thread and starts the reader once the named thread's entry no
// longer holds its id.
IsWindow(arg: *u8) {
    if Is.ran.Add(1) != 0 {
        return
    }
    Is.xend.Store(1)
    k := Cast[int](Is.xslot.Load()) - 1
    xid := Trunc[u32](Is.xid.Load())
    deadline := Now() + 5_000_000_000
    for MadeWord(k).Load() == xid {
        if Now() > deadline {
            Is.late.Store(1)
            return
        }
        SleepNanos(1_000_000)
    }
    y := ThreadStart(IsReader, raw.Null[u8](), 65536)
    if y.err != core.SysErr.None {
        Is.late.Store(1)
        return
    }
    Is.yid.Store(Cast[u64](y.value))
    for Is.yin.Load() == 0 || IsSlotOf(Trunc[u32](y.value)) < 0 {
        if Now() > deadline {
            Is.late.Store(1)
            return
        }
        SleepNanos(1_000_000)
    }
    SleepNanos(50_000_000)
}

test "InterruptSlot an interrupt of a thread that ends in its window cancels no other thread's call" {
    p := Pipe()
    Assert(p.err == core.SysErr.None)
    Is.rh.Store(Cast[u64](p.value))
    x := ThreadStart(IsNamed, raw.Null[u8](), 65536)
    Assert(x.err == core.SysErr.None)
    Is.xid.Store(Cast[u64](x.value))
    for Is.xrun.Load() == 0 {
        SleepNanos(1_000_000)
    }
    k := IsSlotOf(Trunc[u32](x.value))
    Assert(k >= 0)
    Is.xslot.Store(Cast[u64](k + 1))
    _ = SysTestHook(15, IsWindow, raw.Null[u8](), true)
    ok := ThreadInterrupt(Trunc[uint](x.value))
    _ = SysTestHook(15, IsWindow, raw.Null[u8](), false)
    Assert(ok)
    Assert(Is.ran.Load() == 1 && Is.late.Load() == 0)
    // The reader was named by no interrupt: still blocked.
    SleepNanos(50_000_000)
    Assert(Is.res.Load() == 0)
    one: [1]u8 = [65]
    Assert(WriteSync(Trunc[uint](p.os), &one, -1).err == core.SysErr.None)
    deadline := Now() + 5_000_000_000
    for Is.res.Load() == 0 && Now() < deadline {
        SleepNanos(1_000_000)
    }
    Assert(Is.res.Load() == 2)
    // The ended thread's id leaves the table once the interrupt is done.
    for IsSlotOf(Trunc[u32](x.value)) >= 0 && Now() < deadline {
        SleepNanos(1_000_000)
    }
    Assert(IsSlotOf(Trunc[u32](x.value)) < 0)
    _ = Close(Trunc[uint](p.value))
    _ = Close(Trunc[uint](p.os))
}
