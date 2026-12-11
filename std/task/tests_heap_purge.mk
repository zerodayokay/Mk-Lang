// Why: an idle carrier is where the heap's free pages go back to the OS
// (TrimSpare's rt.PurgeHeap); a process that goes quiet, with no timer
// armed, must still come back for the purge's later passes and give the
// pages back.
//
// What: RT-HeapPurge-Idle.
//
// How: spans of 1 MiB are taken, touched and two in three freed, so each
// segment keeps a block and TrimHeap does not reach the freed pages; the
// test then sleeps once for PiQuiet, a few purge periods, and the freed
// pages must no longer be committed. Without an idle carrier coming back
// on its own, the carriers would wait for the one sleep's timer only, and
// the pages would stay. Its verdict depends on wall-clock time (the purge
// within the sleep), so the Go harnesses judge it only under MK_TIMING=1
// (stdTimingBlocks, rtsTimingBlocks).

import std.core
import std.raw
import std.rt

// PiSpan is the span the block takes (1 MiB, 16 pages), PiSpans how many.
const PiSpan: int = 1 << 20
const PiSpans: int = 24

// PiQuiet is the one sleep: five purge periods.
const PiQuiet: i64 = 5 * rt.PurgeDelayNs

test "RT-HeapPurge-Idle a quiet process gives back the heap pages it freed within a few purge periods" (sys: &System) {
    var ps: [24]*u8 = [raw.Null[u8](); 24]
    Assert(ps.Len() == PiSpans)
    for j in 0..PiSpans {
        p := rt.HeapAlloc(PiSpan, 16)
        Assert(!raw.IsNull(p))
        unsafe "a fresh block of PiSpan bytes" {
            raw.Write(p, Trunc[u8](j + 1))
            raw.Write(raw.Offset(p, PiSpan - 1), Trunc[u8](j + 1))
        }
        ps[j] = p
    }
    for j in 0..PiSpans {
        if j % 3 != 0 {
            rt.HeapFree(ps[j], PiSpan, 16)
        }
    }
    Assert(rt.HeapPurgePending())
    before := rt.HeapPurgeablePages()
    Assert(before >= PiSpans * 2 / 3 * 16)
    sys.io.Sleep(core.DurationOf(PiQuiet)) else {
        Assert(false)
    }
    after := rt.HeapPurgeablePages()
    // Less than one span's pages: whatever the runtime freed meanwhile.
    Assert(after < 16)
    for j in 0..PiSpans {
        if j % 3 == 0 {
            unsafe "ps[j] is live" {
                Assert(raw.Read(ps[j]) == Trunc[u8](j + 1))
                Assert(raw.Read(raw.Offset(ps[j], PiSpan - 1)) == Trunc[u8](j + 1))
            }
            rt.HeapFree(ps[j], PiSpan, 16)
        }
    }
    FNote("free committed heap pages before and after the quiet sleep", i64(before * 1_000 + after))
}
