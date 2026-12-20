// Why: a slow first file can leave every later report waiting for output.
// What: Window, Slot and the paged writer used by the search tasks.
// How: file i gets slot i % width from dispatch until its last page is
// printed. Each slot has a page of its own, so later files cannot take
// the space or the wakeup the oldest file needs.

import std.fs
import std.math
import std.sync
import std.text
import src.search

const PageBytes = 16384
const QueueBytes = 4 * 1024 * 1024

// Leave work queued for another round even when every worker is busy.
// The byte limit caps the width independently of the requested parallelism.
Width(files: int, threads: int): int {
    limit := QueueBytes / PageBytes
    return math.Min(files, math.Min(limit, 2 * math.Min(threads, limit)))
}

struct Window {
    jobs: Chan[int]
    slots: HeapList[Slot]
}

Window.New(h: &Alloc, width: int): OutOfMemory!Window from h {
    jobs := try Chan[int].New(h, width)
    onerr jobs.Free(h)
    var slots := try HeapList[Slot].WithCapacity(h, width)
    onerr slots.Free(h)
    for _ in 0..width {
        try slots.Push(h, Slot(
            page: Mutex[Page].New(Page(..zero)),
            ready: sync.Notify.New(),
            drained: sync.Notify.New(),
        ))
    }
    return Window(jobs, slots)
}

impl Free for Window {
    Free(self, h: &Alloc) {
        Window(jobs, slots) := self
        slots.Free(h)
        jobs.Free(h)
    }
}

Window.At(&self, index: int): &Slot {
    return &self.slots[index % self.slots.Len()]
}

struct Slot {
    page: Mutex[Page]
    ready: sync.Notify
    drained: sync.Notify
}

// The last page, possibly empty, carries the file's outcome. The printer
// already knows the file name, so errors need no variable-sized storage.
struct Page {
    data: [PageBytes]u8
    n: int
    end: ?Report
}

type Problem = fs.Error | ReadError | Changed | OutOfMemory | WriteError

enum Report {
    Searched(sum: search.Summary)
    Failed(e: Problem)
    NoArena
    Binary
}

// Publish one page. Only a non-final page needs a reply. After a final
// page the worker can take another job, and dispatch controls slot reuse.
Slot.Publish(&self, io: Io, bytes: []u8, end: ?Report): Canceled!void {
    var g := try self.page.Lock(io)
    p := g.Mut()
    p.n = bytes.Len()
    (mut p.data[..p.n]).CopyFrom(bytes)
    p.end = end
    g.Unlock()
    self.ready.NotifyOne()
    if end.IsNone() {
        try self.drained.Wait(io)
    }
}

struct Output {
    io: Io
    slot: &Slot
    buf: mut []u8
    n: int
}

const Pages = text.Sink[Output].New(WritePages)

// Search writes complete UTF-8 runs. A Text.Writer on the receiving end
// requires each write to be valid too. Buffer here so a page never ends
// partway through a scalar, even for a run larger than the whole window.
WritePages(dst: mut Output, bytes: []u8): WriteError!void {
    var off := 0
    for off < bytes.Len() {
        var take := math.Min(dst.buf.Len() - dst.n, bytes.Len() - off)
        if off + take < bytes.Len() {
            for take > 0 && bytes[off + take] & 0xC0 == 0x80 {
                take -= 1
            }
        }
        (mut dst.buf[dst.n..dst.n + take]).CopyFrom(bytes[off..off + take])
        dst.n += take
        off += take
        if off < bytes.Len() {
            dst.slot.Publish(dst.io, dst.buf[..dst.n], none) else fail WriteError
            dst.n = 0
        }
    }
}
