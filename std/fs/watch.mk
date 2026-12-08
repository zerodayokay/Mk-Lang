// Why: development servers, hot reloaders and configuration monitors need
// cross-platform non-blocking file and directory change notifications routed
// through Io, with deterministic events under std.sim.
//
// What: WatchOptions, DefaultWatchOptions, WatchKind, WatchEvent, Watcher
// (Next, Close) and Watch.
//
// How: wraps std.rt's WatchOpen, WatchNext and WatchClose in a linear Send
// handle (not Share, via zero-size Cell). WatchNext reads into a 1 KiB stack
// buffer first and grows in the caller's Arena only when an event path exceeds
// it, never losing queued events on retry or Scope cancellation.

import std.core
import std.rt

const WatchSmallBufBytes: int = 1024
const WatchMaxPathBytes: int = 1 << 20
const WatchStatusReady: i64 = 0

/// Options for fs.Watch. Start from DefaultWatchOptions.
export struct WatchOptions {
    /// Watch subdirectories recursively as well as the root directory.
    export recursive: bool
    sealed: u8
}

/// Default options for fs.Watch: non-recursive.
export const DefaultWatchOptions: WatchOptions = WatchOptions(recursive: false, sealed: 0)

/// The kind of change reported by Watcher.Next. Open so future versions may
/// add variants.
export open enum WatchKind {
    /// A file or directory was created.
    Create
    /// A file's contents or metadata were modified.
    Modify
    /// A file or directory was removed.
    Remove
    /// A file or directory was renamed or moved.
    Rename
    /// The OS event queue overflowed and intermediate events may have been lost.
    Overflow
}

/// One change notification returned by Watcher.Next.
export struct WatchEvent {
    /// What kind of change occurred.
    export kind: WatchKind
    /// Relative path within the watched directory, or the watched file's name
    /// (empty on Overflow).
    export path: str
}

/// A live file system watcher. Linear: end it with Close. It is Send but not
/// Share.
export linear struct Watcher {
    h: uint
    nosh: [0]Cell[u8]
}

// WatchKindOf maps core.IoWatch* codes to WatchKind.
WatchKindOf(code: i64): WatchKind {
    if code == i64(core.IoWatchCreate) {
        return WatchKind.Create
    }
    if code == i64(core.IoWatchRemove) {
        return WatchKind.Remove
    }
    if code == i64(core.IoWatchRename) {
        return WatchKind.Rename
    }
    if code == i64(core.IoWatchOverflow) {
        return WatchKind.Overflow
    }
    return WatchKind.Modify
}

/// Opens a file system watcher on path (a directory or single file) using
/// opts. Events after Watch returns are captured via inotify on Linux,
/// ReadDirectoryChangesW on Windows, kqueue EVFILT_VNODE on macOS, and
/// deterministic virtual events under std.sim. Fails with NotFound when path
/// does not exist, Canceled in a cancelled scope, or the OS's fs.Error member.
/// O(subdirs) when recursive on Linux, else O(1); allocates internal watch
/// state freed by Watcher.Close.
export Watch(a: &Arena, io: Io, path: str, opts: WatchOptions): Error!Watcher {
    _ = a
    h := try Check(rt.WatchOpen(io, path.AsBytes(), opts.recursive))
    return Watcher(h: Trunc[uint](h), nosh: [])
}

/// Waits non-blockingly for the next file system change event, allocating the
/// event's path text in a. Respects Scope cancellation (failing with Canceled
/// without closing the watcher or losing buffered events). Fails with
/// OutOfMemory when a cannot hold the path, Utf8Error if the path bytes are
/// not UTF-8, or the OS's fs.Error member. O(path) besides the wait; allocates
/// the event path in a.
export Watcher.Next(mut self, a: &Arena, io: Io): Error|OutOfMemory!WatchEvent from a {
    var small: [WatchSmallBufBytes]u8 = [0; WatchSmallBufBytes]
    var w := core.IoWords(a: 0, b: 0, c: 0, d: 0)
    r := rt.WatchNext(io, self.h, mut small[..], mut w)
    n := try Check(r)
    if w.b == WatchStatusReady {
        if n < 0 || n > i64(WatchSmallBufBytes) {
            fail Os(code: 0)
        }
        len := int(n)
        if len == 0 {
            return WatchEvent(kind: WatchKindOf(w.a), path: "")
        }
        out := try a.Slice[u8](len)
        for i in 0..len {
            out[i] = small[i]
        }
        s := rt.StrFrom(out[..]) else {
            fail Utf8Error
        }
        return WatchEvent(kind: WatchKindOf(w.a), path: s)
    }
    // Path exceeded small buffer: allocate exact length reported in n and retry.
    if n <= 0 || n > i64(WatchMaxPathBytes) {
        fail Os(code: 0)
    }
    need := int(n)
    big := try a.Slice[u8](need)
    w = core.IoWords(a: 0, b: 0, c: 0, d: 0)
    m := try Check(rt.WatchNext(io, self.h, big, mut w))
    if w.b != WatchStatusReady || m < 0 || m > i64(need) {
        fail Os(code: 0)
    }
    s := rt.StrFrom(big[0..int(m)]) else {
        fail Utf8Error
    }
    return WatchEvent(kind: WatchKindOf(w.a), path: s)
}

/// Closes the watcher and releases all OS handles and internal state. Never
/// fails and is not a cancellation point. O(1); frees watch resources.
export Watcher.Close(self, io: Io) {
    rt.WatchClose(io, self.h)
    Watcher(h: _, nosh: _) := self
}
