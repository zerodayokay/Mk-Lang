// Why: A file produced a piece at a time must replace its old version
// only after every piece has reached the device.
//
// What: StageAtomic, StagedFile (Writer, Commit, Abandon), CommitResult
// and WriteAtomic.
//
// How: The stage owns a same-directory temporary file. The buffer and
// first write error live in the stage so ending a Writer loan loses
// neither. Rename separates a failed replacement from a published one
// whose directory sync failed.

import std.core
import std.rt

/// One replacement in progress. The stage borrows the destination, the
/// arena holding the temporary path and the caller's buffer. It keeps the
/// Io passed to StageAtomic. End it once with Commit or Abandon.
export linear view struct StagedFile {
    io: Io
    path: str
    dir: str
    temp: str
    sink: StageSink
    empty: [0]u8
}

// StageWrites has no inline buffer. The first used bytes of buf belong
// to the stage across Writer loans. A failed write may have sent a prefix
// so the first failure rules out further writes and publication.
linear view struct StageSink {
    file: File
    buf: mut []u8
    used: int
    fault: ?Error
}

/// The outcome of a consuming Commit. Only Failed leaves the destination
/// unpublished. Unconfirmed has already replaced it.
export enum CommitResult {
    /// The rename and parent directory sync both succeeded.
    Published
    /// The first write, data sync, close or rename error, before publication.
    Failed(cause: Error)
    /// The rename succeeded but the parent directory sync failed.
    Unconfirmed(cause: Error)
}

/// Begins an atomic replacement of path with a new file in its directory,
/// opened exclusively with CreateTemp's permissions. The mutable buffer
/// holds pending bytes until Flush or Commit. An empty buffer writes
/// directly. Keep the directory and the meaning of path stable until then.
///
/// InvalidPath for an empty path, IsDirectory for a trailing separator,
/// otherwise CreateTemp's errors, including Canceled and OutOfMemory.
/// O(path length) plus CreateTemp. The stage allocates the temporary path
/// in a and three extra bytes for a Windows drive-relative parent.
export StageAtomic(
    a: &Arena,
    io: Io,
    path: str,
    buf: mut []u8,
): Error|OutOfMemory!StagedFile from a, path, buf {
    (dir, prefix, win) := try AtomicParent(a, io, path)
    (file, path: temp) := try TempIn(a, io, dir, prefix, win)
    sink := StageSink(file, buf, used: 0, fault: none)
    return StagedFile(io, path, dir, temp, sink, empty: [])
}

// A Sim and a tape both carry a slot and token. Only a Sim always reads
// \ as a separator. Ask the backend for an ambiguous path, so a Recorder
// over a POSIX disk sees a literal \ and its replay makes the same calls.
// Keep the original call sequence and / join for ordinary recorded paths.
AtomicStyle(io: Io, path: str): Error!i64 {
    if core.IsNative(io) || (core.IoFlags(io) & SimBits) == 0 {
        return if Target.os == core.Os.Windows { core.IoPathWindows } else { core.IoPathPosix }
    }
    b := path.AsBytes()
    if !path.Has("\\") && !(b.Len() >= 2 && b[1] == b':') {
        return core.IoPathSim
    }
    r := rt.PathStyle(io)
    // A custom table without the query keeps its old path rules.
    if r.err == core.SysErr.Unsupported {
        return core.IoPathSim
    }
    return try Check(r)
}

AtomicParent(
    a: &Arena,
    io: Io,
    path: str,
): Error|OutOfMemory!(dir: str, prefix: str, win: bool) from a, path {
    b := path.AsBytes()
    if b.Len() == 0 {
        fail InvalidPath
    }
    style := try AtomicStyle(io, path)
    win := style == core.IoPathWindows
    backslash := style != core.IoPathPosix
    var start := b.Len()
    for start > 0 && !IsSep(b[start - 1], backslash) {
        start -= 1
    }
    drive := win && b.Len() >= 2 && b[1] == b':'
    dir := if start == 0 {
        if drive {
            start = 2
            parent := try a.Slice[u8](3)
            parent[0] = b[0]
            parent[1] = b':'
            parent[2] = b'.'
            str.From(parent[..]) else fail InvalidPath
        } else {
            "."
        }
    } else if start == 1 || (drive && start == 3) {
        path[..start]
    } else {
        path[..start - 1]
    }
    if start == b.Len() {
        fail IsDirectory
    }
    // On Windows the short alias of .tmp-... starts with T, without
    // the leading dot. Use a digit instead for a possible T or t match.
    // Both the long name and its alias then differ from the destination
    // from their first byte, even with a fixed random suffix.
    prefix := match b[start] {
        b'.' { "tmp-" }
        b'T' | b't' { "0tmp-" }
        _ { ".tmp-" }
    }
    return (dir, prefix, win)
}

const StageWrites = core.WritePortMut[StageSink].New(StageWrite, StageFlush)

/// Lends the stage's output exclusively. Writes of n bytes cost O(n)
/// plus any flush. A run larger than the buffer goes straight to the file.
/// Flush drains pending bytes without syncing. Dropping the Writer keeps
/// them for the next loan or Commit. Buffered reports only the Writer's
/// own inline buffer, which is empty.
///
/// A write or flush failure, including cancellation, gives WriteError.
/// Later nonempty writes and flushes fail too. Abandon the stage or call
/// Commit for the original fs.Error. O(1) to lend, no allocation.
export StagedFile.Writer(mut self): Writer from self {
    return (&StageWrites).Writer(self.io, mut self.sink, mut self.empty)
}

StageWrite(s: mut StageSink, io: Io, data: []u8): WriteError!void {
    if s.fault.IsSome() {
        fail WriteError
    }
    if data.Len() > s.buf.Len() - s.used {
        try StageFlush(s, io)
        if data.Len() > s.buf.Len() {
            s.file.WriteAll(io, data) else e {
                s.fault = some(e)
                fail WriteError
            }
            return
        }
    }
    (mut s.buf[s.used..s.used + data.Len()]).CopyFrom(data)
    s.used += data.Len()
}

StageFlush(s: mut StageSink, io: Io): WriteError!void {
    if s.fault.IsSome() {
        fail WriteError
    }
    if s.used > 0 {
        s.file.WriteAll(io, s.buf[..s.used]) else e {
            s.fault = some(e)
            fail WriteError
        }
        s.used = 0
    }
}

/// Consumes the stage on every outcome. Flushes pending bytes, calls
/// SyncData, closes the file, renames it over path and calls SyncDir on
/// the parent. Failed reports the first error before rename and cleans
/// up as Abandon does. Unconfirmed reports a directory sync failure after
/// publication. Cancellation follows the same rule. Never repeat the
/// replacement just to retry a directory sync.
///
/// O(pending bytes) plus the syncs, close and rename. Allocates nothing.
export StagedFile.Commit(self): CommitResult {
    return Publish(self, true)
}

// The whole-slice call skips the directory sync on native Windows.
Publish(stage: StagedFile, sync_dir: bool): CommitResult {
    StagedFile(io, path, dir, temp, sink, ..) := stage
    StageSink(file, buf, used, fault) := sink
    var f := file
    if e := fault {
        return Reject(io, f, temp, e)
    }
    if used > 0 {
        f.WriteAll(io, buf[..used]) else e return Reject(io, f, temp, e)
    }
    f.SyncData(io) else e return Reject(io, f, temp, e)
    f.Close(io) else e return Reject(io, f, temp, e)
    Rename(io, temp, path) else e {
        Remove(io.NoCancel(), temp) else {}
        return CommitResult.Failed(cause: e)
    }
    if sync_dir {
        SyncDir(io, dir) else e return CommitResult.Unconfirmed(cause: e)
    }
    return CommitResult.Published
}

Reject(io: Io, file: File, temp: str, cause: Error): CommitResult {
    file.Abandon()
    Remove(io.NoCancel(), temp) else {}
    return CommitResult.Failed(cause)
}

/// Consumes the stage, discarding pending bytes without publishing.
/// Closes the file and tries to remove the temporary name even under
/// cancellation. Ignores cleanup errors. O(1) runtime calls, no allocation.
export StagedFile.Abandon(self) {
    StagedFile(io, temp, sink, ..) := self
    StageSink(file, ..) := sink
    file.Abandon()
    Remove(io.NoCancel(), temp) else {}
}

/// Atomically replaces path with data. Stages, syncs, closes and renames
/// as StageAtomic and Commit do. Returns the creation or pre-publication
/// error. Parent directory sync is best effort on POSIX and std.sim and
/// skipped on native Windows. Use Commit to check it. O(data length) plus
/// path processing and system calls. It allocates only the paths in a.
export WriteAtomic(a: &Arena, io: Io, path: str, data: []u8): Error|OutOfMemory!void {
    var empty: [0]u8 = []
    var stage := try StageAtomic(a, io, path, mut empty)
    onerr stage.Abandon()
    try stage.sink.file.WriteAll(io, data)
    match Publish(stage, !PathWin(io)) {
        .Published | .Unconfirmed(..) {}
        .Failed(cause) { fail cause }
    }
}
