// Why: a caller must be able to fall back when the large task slots run out.
// What: TestRtTryThreadNoSlot checks the public error, callback and join.
// How: limit the test process to its main slot before creating any workers.
// Repeated refusals must leave a carrier free once the limit is lifted.

package std

import "testing"

func TestRtTryThreadNoSlot(t *testing.T) {
	fixtures := map[string]string{
		"rt/limitprobe.mk": `export LimitWorkerSlots(full: bool) {
    r := RegionOf(ClassLarge)
    unsafe "Main is the only task in this process until the limit is lifted" {
        Lock(&(*r).lock)
        Assert((*r).free_count == 0 && (*r).cold_count == 0)
        (*r).usable = if full { (*r).next } else { (*r).slots }
        Unlock(&(*r).lock)
    }
}
`,
		"runtime/limitprobe.mk": `import std.rt

export LimitWorkerSlots(full: bool) {
    rt.LimitWorkerSlots(full)
}
`,
	}
	const probe = `import std.atomic
import std.runtime

var Calls: atomic.Atomic[u32] = atomic.Atomic[u32].New(0)

Work(io: Io) {
    _ = Calls.FetchAdd(1, atomic.SeqCst)
}

Start(io: Io): runtime.ThreadUnavailable!runtime.Joined {
    return try runtime.TryThread(io, Work)
}

Join(j: runtime.Joined, io: Io) {
    for {
        j.Join(io.NoCancel()) else { continue }
        return
    }
}

export Main(sys: &System) {
    runtime.LimitWorkerSlots(true)
    for _ in 0..257 {
        unexpected := Start(sys.io) else { continue }
        Join(unexpected, sys.io)
        Assert(false)
    }
    Assert(Calls.Load(atomic.SeqCst) == 0)
    runtime.LimitWorkerSlots(false)
    worker := Start(sys.io) else {
        Assert(false)
        return
    }
    Join(worker, sys.io)
    Assert(Calls.Load(atomic.SeqCst) == 1)
}
`
	for _, flags := range [][]string{nil, {"--release"}} {
		exe := buildNative(t, fixtures, probe, flags...)
		wantRun(t, runNative(t, exe, ""), 0, "")
	}
}
