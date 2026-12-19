// Why: a test that stops at the first successful call can miss a failed
// resize handled internally, or a leak on a later error path.
// What: CheckAllocations and its two diagnostics.
// How: give each attempt a fresh counter and fault schedule. Stop only
// when the selected request did not occur and all storage was released.

import std.mem

/// The half-open range was invalid, ran out before the clean run, or
/// the exercise stopped before reaching the expected prefix. The fields
/// identify the next expected request and the last observed request count.
export error AllocationLimit(at: int, requests: int)

/// An exercise returned with storage still charged to its allocator.
export error AllocationLeak(at: int, blocks: int, bytes: int)

/// Run exercise once per allocation or growing resize starting at first
/// (zero based). With persistent set, the chosen request and all later
/// requests fail. Otherwise only the chosen request fails. Rebuild the
/// same initial state on every call. Check results and recovery in the
/// callback, then release everything charged through f.Alloc().
///
/// Return the number of distinct requests refused and the highest live
/// byte count across all runs, including the final run without refusal.
/// end is exclusive and must allow that last run. AllocationLimit reports
/// an invalid range, exhaustion or a shortened prefix. AllocationLeak
/// reports the first nonzero final count. The helper uses O(1) stack
/// per run, makes no allocations of its own and invokes the callback
/// synchronously up to end - first times. Use one task at a time.
export CheckAllocations(
    inner: &Alloc,
    first: int,
    end: int,
    persistent: bool,
    const exercise: fn(f: &mem.Failing, at: int),
): AllocationLimit|AllocationLeak!(points: int, peak: int) {
    if first < 0 || end <= first { fail AllocationLimit(at: first, requests: 0) }
    var peak := 0
    var requests := 0
    for at in first..end {
        count := mem.Counting.New(inner)
        f := if persistent { mem.Failing.NewFrom(count.Alloc(), at) } else {
            mem.Failing.New(count.Alloc(), at)
        }
        exercise(&f, at)
        try CheckReleased(&count, at)
        if count.Peak() > peak { peak = count.Peak() }
        requests = f.Requests()
        if f.Failed() == 0 {
            if requests != at { fail AllocationLimit(at, requests) }
            return (points: at - first, peak)
        }
    }
    fail AllocationLimit(at: end, requests)
}

// Check both counts. Zero-length blocks can still require release.
CheckReleased(count: &mem.Counting, at: int): AllocationLeak!void {
    if count.Live() != 0 || count.Bytes() != 0 {
        fail AllocationLeak(at, blocks: count.Live(), bytes: count.Bytes())
    }
}
