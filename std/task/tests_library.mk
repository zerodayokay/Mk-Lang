// Why: only a running library task may acquire the process heap by lookup.
// What: RT-LibraryHeap checks all admission states and the executable case.
// How: run the same decision as LibraryHeap on a task without changing the
// test process's live scheduler or trying to restart a stopped runtime.

import std.raw
import std.rt

NoLibraryHeap(h: ?&Heap) {
    if found := h {
        _ = found
        Assert(false)
    }
}

test "RT-LibraryHeap library heap follows admission and shutdown" (sys: &System) {
    NoLibraryHeap(LibraryHeap())
    NoLibraryHeap(HeapForLibrary(LibRunning, false, false))
    for state in [LibNone, LibStarting, LibStopped] {
        NoLibraryHeap(HeapForLibrary(state, true, false))
    }
    NoLibraryHeap(HeapForLibrary(LibStopping, true, true))
    scope s := sys.io.Scope() {
        s.go CheckLibraryTask()
    }
}

CheckLibraryTask() {
    for state in [LibRunning, LibStopping] {
        heap := HeapForLibrary(state, true, false) else {
            Assert(false)
            return
        }
        Assert(raw.Addr(raw.Of(heap)) == raw.Addr(raw.Of(rt.ProcessHeap())))
    }
}
