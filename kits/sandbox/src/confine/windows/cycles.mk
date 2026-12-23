// Why: Windows charges processor time by the tick of the system clock, so a
// program that pauses at each tick is charged for almost none of what it uses.
//
// What: Moment and MomentNow, SpentNs, which tells from the cycles of a
// process how long it had a processor, and HasSteadyCounter, which tells
// whether that can be told.
//
// How: Windows adds up the cycles of a thread whenever it stops running, and
// reads them from the counter that runtime.Cycles reads. Their rate is not
// documented, so it is taken from the same counter and the monotonic clock
// over the run itself. That holds where the processor states that its counter
// keeps one rate at every speed. Elsewhere the cycles are not used.

import c.windows
import std.math
import std.raw
import std.runtime

const Longest: i64 = 0x7FFF_FFFF_FFFF_FFFF
const HighestLeaf: u32 = 0x8000_0000
const PowerLeaf: u32 = 0x8000_0007
const SteadyBit: u32 = 1 << 8

// A pair read within this time is close enough. The thread can lose its
// processor in between, and then the pair is read again.
const CloseNs: i64 = 1000
const MostReads: int = 32

// Moment is one point in time by the monotonic clock and by the counter.
struct Moment {
    ns: i64
    cycles: u64
}

// MomentNow reads both, and gives the closest pair of its reads.
MomentNow(): Moment {
    var best := Zero[Moment]()
    var gap: i64 = 0
    for i in 0..MostReads {
        before := NowNs()
        cycles := runtime.Cycles()
        after := NowNs()
        if i == 0 || after - before < gap {
            gap = after - before
            best = Moment(ns: before + gap / 2, cycles)
        }
        if gap <= CloseNs {
            break
        }
    }
    return best
}

// SpentNs is how long a process with this many cycles had a processor, when
// the counter went from start to now meanwhile. It is 0 while nothing can be
// told from the two, and the greatest i64 for more than that holds.
SpentNs(cycles: u64, start: Moment, now: Moment): i64 {
    if now.cycles <= start.cycles || now.ns <= start.ns {
        return 0
    }
    passed := now.cycles - start.cycles
    (hi, lo) := math.MulWide(cycles, Cast[u64](now.ns - start.ns))
    if hi >= passed {
        return Longest
    }
    (q, ..) := math.DivWide(hi, lo, passed)
    return if q > Cast[u64](Longest) { Longest } else { Cast[i64](q) }
}

// CyclesOf is what all threads of process used, also when it has ended.
CyclesOf(process: uint): ?u64 {
    var cycles: u64 = 0
    unsafe "kernel32; the process handle is open and cycles is one 8-byte integer" {
        ok := windows.QueryProcessCycleTime(
            raw.FromAddr[void](process),
            raw.OfMut(mut cycles),
        )
        return if ok != 0 { some(cycles) } else { none }
    }
}

// HasSteadyCounter is whether the processor states that its counter keeps one
// rate at every speed and in every state of rest.
HasSteadyCounter(): bool {
    if Cpuid(HighestLeaf).a < PowerLeaf {
        return false
    }
    return Cpuid(PowerLeaf).d & SteadyBit != 0
}

// Cpuid writes rbx, which asm may not name, so the template keeps it in t.
Cpuid(leaf: u32): (a: u32, d: u32) {
    var a := leaf
    var b: u32 = 0
    var c: u32 = 0
    var d: u32 = 0
    unsafe "cpuid writes only eax to edx, and rbx is kept in t around it" {
        asm("mov {t:r}, rbx\ncpuid\nxchg {t:r}, rbx", t: out(reg) b, inout("eax") a, inout("ecx") c, out("edx") d, options(nomem, nostack, preserves_flags))
    }
    return (a, d)
}
