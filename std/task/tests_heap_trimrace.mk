// Why: TrimHeap releases empty segments while other carriers allocate and
// free spans and small blocks; a segment released while any of its pages
// or headers is still reached would fault or hand out a block twice.
//
// What: RT-HeapTrimRace-Spans, with the helpers HtSpans, HtTrimmer and
// HtWave.
//
// How: four tasks churn 1 MiB spans (16 pages: a few per segment, so
// segments fill and empty all the time), two churn small blocks
// (HmChurn), and one more calls rt.TrimHeap until they end, over three
// waves; every block is written at both ends and checked before its free,
// and after the waves a final trim must bring the segment count back.

import std.raw
import std.rt

const HtLive: int = 16
const HtSpan: int = 1 << 20

// HtSpans keeps up to HtLive live spans of HtSpan bytes for n steps,
// checking each one's first and last byte before it frees it.
HtSpans(seed: u64, n: int, bad: &raw.Atomic[u32]) {
    var live: [16]*u8 = [raw.Null[u8](); 16]
    var tag: [16]u8 = [0; 16]
    var x := seed
    for k in 0..n {
        x = Mix(x)
        i := Trunc[int](x % Trunc[u64](HtLive))
        if !raw.IsNull(live[i]) {
            unsafe "live[i] is a block of HtSpan bytes this task wrote" {
                if raw.Read(live[i]) != tag[i] || raw.Read(raw.Offset(
                    live[i],
                    HtSpan - 1,
                )) != tag[i] ^ 0xFF {
                    _ = bad.Add(1)
                }
            }
            rt.HeapFree(live[i], HtSpan, 16)
            live[i] = raw.Null[u8]()
        } else {
            p := rt.HeapAlloc(HtSpan, 16)
            if raw.IsNull(p) {
                _ = bad.Add(1)
            } else {
                t := Trunc[u8](x >> 24)
                unsafe "p is a fresh block of HtSpan bytes" {
                    raw.Write(p, t)
                    raw.Write(raw.Offset(p, HtSpan - 1), t ^ 0xFF)
                }
                live[i] = p
                tag[i] = t
            }
        }
        if k % 7 == 0 {
            YieldNow()
        }
    }
    for i in 0..HtLive {
        if !raw.IsNull(live[i]) {
            rt.HeapFree(live[i], HtSpan, 16)
        }
    }
}

// HtTrimmer calls rt.TrimHeap until stop is not 0, yielding between calls.
HtTrimmer(stop: &raw.Atomic[u32], trims: &raw.Atomic[u32]) {
    for stop.Load() == 0 {
        if rt.TrimHeap() {
            _ = trims.Add(1)
        }
        YieldNow()
    }
}

// HtWave runs the churning tasks of one wave, then sets stop.
HtWave(io: Io, wave: int, bad: &raw.Atomic[u32], stop: &raw.Atomic[u32]) {
    scope s := io.Scope() {
        for k in 0..4 {
            s.go HtSpans(Trunc[u64](wave * 16 + k) * 0x9E37_79B9 + 1, 600, bad)
        }
        for k in 0..2 {
            s.go HmChurn(io, Trunc[u64](wave * 16 + k) * 0x1234_5678 + 7, 20_000, bad)
        }
    }
    stop.Store(1)
}

test "RT-HeapTrimRace-Spans spans and small blocks churn on several tasks while another trims the heap; every block keeps its bytes" (sys: &System) {
    bad := raw.Atomic[u32].New(0)
    trims := raw.Atomic[u32].New(0)
    s0 := rt.HeapSegments()
    for wave in 0..3 {
        stop := raw.Atomic[u32].New(0)
        scope s := sys.io.Scope() {
            s.go HtTrimmer(&stop, &trims)
            s.go HtWave(sys.io, wave, &bad, &stop)
        }
    }
    Assert(bad.Load() == 0)
    for rt.TrimHeap() {
    }
    Assert(rt.HeapEmptySegments() <= 8)
    // Small blocks still in the carriers' magazines keep a few pages, and
    // so their segments, in use.
    Assert(rt.HeapSegments() <= s0 + 8 + 1 + 4)
    FNote(
        "trim race segments at the start and the end, and the trims that released one",
        i64(s0 * 1_000_000 + rt.HeapSegments() * 1_000) + i64(trims.Load()),
    )
}
