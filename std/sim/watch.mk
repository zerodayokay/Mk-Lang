// Why: code using fs.Watch must run deterministically under std.sim with real
// in-memory disk events, zero mocks, and full Scope cancellation and Restart
// parity.
//
// What: SimWatch, SimWatchEv, WatchEmit, WatchCloseHand, FreeWatches,
// CallWatchOpen, CallWatchNext and CallWatchClose.
//
// How: each open watcher registers a SimWatch in World.watches backed by a
// foreign runtime handle (HWatch). Disk mutations (open/create, write,
// truncate, mkdir, rename, remove) push matching relative-path events onto
// each live watcher's FIFO queue and wake parked BNet / MainWait waiters.

import std.core

const SimWatchMaxEvents: int = 1024

struct SimWatchEv {
    kind: u32
    path: Vec[u8]
}

struct SimWatch {
    alive: bool
    root: Vec[u8]
    is_file: bool
    recursive: bool
    events: Vec[SimWatchEv]
}

// WatchRelPath checks whether changed matches watch (root, is_file, recursive)
// and writes the event's relative path into out, returning its length or -1 if
// it does not match.
WatchRelPath(root: []u8, is_file: bool, recursive: bool, changed: []u8, out: mut []u8): int {
    if is_file {
        if !BytesEq(root, changed) {
            return -1
        }
        pl := ParentLen(changed)
        var start := pl
        if start < changed.Len() && changed[start] == b'/' {
            start += 1
        }
        n := changed.Len() - start
        if n > out.Len() {
            return -1
        }
        for i in 0..n {
            out[i] = changed[start + i]
        }
        return n
    }
    if BytesEq(root, changed) {
        return 0
    }
    var rel_start := 0
    if IsRoot(root) {
        if root[0] == b'/' {
            if changed.Len() <= 1 || changed[0] != b'/' {
                return -1
            }
            rel_start = 1
        } else {
            if changed.Len() == 0 || changed[0] == b'/' || IsRoot(changed) {
                return -1
            }
            rel_start = 0
        }
    } else {
        if changed.Len() <= root.Len() + 1 || !BytesEq(changed[0..root.Len()], root) || changed[root.Len()] != b'/' {
            return -1
        }
        rel_start = root.Len() + 1
    }
    n := changed.Len() - rel_start
    if !recursive {
        for i in 0..n {
            if changed[rel_start + i] == b'/' {
                return -1
            }
        }
    }
    if n > out.Len() {
        return -1
    }
    for i in 0..n {
        out[i] = changed[rel_start + i]
    }
    return n
}

// WatchEmit delivers a deterministic file-system event for the cleaned path p
// to every matching live watcher and wakes parked waiters if any matched.
WatchEmit(w: mut World, kind: u32, p: []u8) {
    if w.watches.Len() == 0 {
        return
    }
    var rel: [4096]u8 = [0; 4096]
    var woke := false
    for i in 0..w.watches.Len() {
        sw := w.watches.Mut(i)
        if !sw.alive {
            continue
        }
        n := WatchRelPath(sw.root.View(), sw.is_file, sw.recursive, p, mut rel[..])
        if n < 0 {
            continue
        }
        if sw.events.Len() >= SimWatchMaxEvents {
            last := sw.events.Len() - 1
            sw.events.Mut(last).kind = core.IoWatchOverflow
            sw.events.Mut(last).path.Truncate(0)
        } else {
            var pv := Vec[u8].Empty()
            if n == 0 || AppendBytes(mut pv, rel[0..n]) {
                if !sw.events.Push(SimWatchEv(kind: kind, path: pv)) {
                    pv.Free()
                }
            } else {
                pv.Free()
            }
        }
        woke = true
    }
    if woke {
        w.watch_woke = true
        WakeNet(w)
    }
}

WatchFreeSlot(sw: mut SimWatch) {
    if !sw.alive {
        return
    }
    sw.root.Free()
    for i in 0..sw.events.Len() {
        sw.events.Mut(i).path.Free()
    }
    sw.events.Free()
    sw.alive = false
}

// FreeWatches releases all live watches on Restart or Free.
FreeWatches(w: mut World) {
    for i in 0..w.watches.Len() {
        WatchFreeSlot(w.watches.Mut(i))
    }
    w.watches.Truncate(0)
    w.watch_woke = false
}

// WatchCloseHand closes a foreign HWatch handle; returns true if h was one.
WatchCloseHand(w: mut World, h: uint): bool {
    i := FindHand(&*w, h, HWatch)
    if i < 0 {
        return false
    }
    wi := w.handles.Get(i).obj
    DropHand(w, i)
    if wi >= 0 && wi < w.watches.Len() {
        WatchFreeSlot(w.watches.Mut(wi))
    }
    return true
}

// CallWatchOpen opens a simulated watcher on path p.
CallWatchOpen(io: Io, p: []u8, recursive: bool): core.IoResult {
    s := str.From(p) else {
        return Fail(core.SysErr.Unsupported)
    }
    var e := NoEntry()
    g := Begin(io, FOpen, mut e)
    if g.err != core.SysErr.None {
        return g
    }
    if !DiskWait(io, mut e) {
        return Dead()
    }
    w := WorldOf(&e)
    var buf: [4096]u8 = [0; 4096]
    pl := CleanPath(s, mut buf[..])
    if pl < 0 {
        Leave(&e)
        return Fail(core.SysErr.InvalidPath)
    }
    cp := buf[0..pl]
    var is_file := false
    if !IsRoot(cp) {
        ni := FindNode(&*w, cp)
        if ni < 0 {
            Leave(&e)
            return Fail(core.SysErr.NotFound)
        }
        is_file = w.nodes.Get(ni).kind != NDir
    }
    var root := Vec[u8].Empty()
    if !AppendBytes(mut root, cp) {
        root.Free()
        Leave(&e)
        return Fail(core.SysErr.NoSpace)
    }
    var idx := -1
    for i in 0..w.watches.Len() {
        if !w.watches.Get(i).alive {
            idx = i
            break
        }
    }
    sw := SimWatch(alive: true, root: root, is_file: is_file, recursive: recursive && !is_file,
        events: Vec[SimWatchEv].Empty())
    if idx < 0 {
        if !w.watches.Push(sw) {
            root.Free()
            Leave(&e)
            return Fail(core.SysErr.NoSpace)
        }
        idx = w.watches.Len() - 1
    } else {
        w.watches.Set(idx, sw)
    }
    r := NewHand(w, HWatch, idx, false)
    if r.err != core.SysErr.None {
        WatchFreeSlot(w.watches.Mut(idx))
    }
    Leave(&e)
    return r
}

// PopWatchEvent tries to pop one event from watch handle h into out.
// err None with w.b == 0: event popped; w.b == 1: out too small (value = needed);
// err Canceled: queue empty (caller waits).
PopWatchEvent(w: mut World, h: uint, out: mut []u8, words: mut core.IoWords): core.IoResult {
    hi := FindHand(&*w, h, HWatch)
    if hi < 0 {
        return Fail(core.SysErr.Closed)
    }
    wi := w.handles.Get(hi).obj
    if wi < 0 || wi >= w.watches.Len() || !w.watches.Get(wi).alive {
        return Fail(core.SysErr.Closed)
    }
    sw := w.watches.Mut(wi)
    if sw.events.Len() == 0 {
        return Fail(core.SysErr.Canceled)
    }
    ev := sw.events.Get(0)
    plen := ev.path.Len()
    if plen > out.Len() {
        words.b = 1
        return Ok(i64(plen))
    }
    v := ev.path.View()
    for i in 0..plen {
        out[i] = v[i]
    }
    words.a = i64(ev.kind)
    words.b = 0
    sw.events.Mut(0).path.Free()
    _ = sw.events.RemoveAt(0)
    return Ok(i64(plen))
}

// CallWatchNext waits deterministically for the next event on watch handle h.
CallWatchNext(io: Io, h: uint, out: mut []u8, words: mut core.IoWords): core.IoResult {
    if Halted(io) {
        return Fail(core.SysErr.Canceled)
    }
    var e := NoEntry()
    g := Begin(io, FNone, mut e)
    if g.err != core.SysErr.None {
        return g
    }
    var r := PopWatchEvent(WorldOf(&e), h, out, words)
    for r.err == core.SysErr.Canceled && IsHolder(&*WorldOf(&e)) {
        var cut: i64 = -1
        if NetBlock(io, mut e, false, -1, mut cut) != core.SysErr.None {
            if e.ok {
                Leave(&e)
            }
            return Dead()
        }
        if Halted(io) {
            Leave(&e)
            return Fail(core.SysErr.Canceled)
        }
        r = PopWatchEvent(WorldOf(&e), h, out, words)
    }
    for r.err == core.SysErr.Canceled && !IsHolder(&*WorldOf(&e)) && MainWaits(&*WorldOf(&e)) {
        st := MainWait(io, mut e, -1)
        if !e.ok {
            return Dead()
        }
        if Halted(io) {
            Leave(&e)
            return Fail(core.SysErr.Canceled)
        }
        r = PopWatchEvent(WorldOf(&e), h, out, words)
        if st != core.SysErr.None {
            break
        }
    }
    if r.err == core.SysErr.Canceled {
        MainAloneCut(WorldOf(&e))
    }
    Leave(&e)
    return r
}

// WatchSettle settles the simulated scheduler if a disk mutation woke a watch.
WatchSettle(io: Io, e: mut Entry) {
    w := WorldOf(&*e)
    if w.watch_woke {
        w.watch_woke = false
        Settle(io, e)
    }
}
