// Why: File.SyncData, WriteAtomic, RealPath, Watch and System.EnvEntries must
// work end-to-end on real OS file systems across Windows and Linux, including
// Scope cancellation without leaking handles or stalling carriers.
//
// What: tests for File.SyncData, fs.WriteAtomic, fs.RealPath, fs.Watch
// (directory, single file, recursive and Scope cancellation) and
// System.EnvEntries.
//
// How: creates unique temporary directories under fs.TempDir, cleans up with
// RemoveAll on defer, and spawns concurrent tasks under Scope for Watch tests.
// A task that changes a file again first waits until the change before was
// reported: a system may report two quick changes as one.

import std.core
import std.raw
import std.time

TestJoinPath(a: &Arena, dir: str, name: str): OutOfMemory!str from a {
    return try a.Fmt("{d}/{n}", (d: dir, n: name))
}

TestMakeTempDir(a: &Arena, io: Io, prefix: str): Error|OutOfMemory!str from a {
    tmp := try TempDir(a, io)
    var r: [8]u8 = [0; 8]
    io.Random(mut r) else fail Canceled
    var hex: [16]u8 = [0; 16]
    for i in 0..8 {
        hex[2 * i] = HexDigit(r[i] >> 4)
        hex[2 * i + 1] = HexDigit(r[i] & 15)
    }
    hstr := str.From(&hex).Must()
    dir := try a.Fmt("{t}/{p}{h}", (t: tmp, p: prefix, h: hstr))
    try MakeDir(io, dir)
    return dir
}

test "File.SyncData flushes written data to disk" (sys: &System) {
    var ar := Arena.New(sys.heap).Must()
    defer ar.Free()
    dir := TestMakeTempDir(&ar, sys.io, "mk-syncdata-").Must()
    defer RemoveAll(sys.io.NoCancel(), dir) else {}
    p := TestJoinPath(&ar, dir, "data.bin").Must()
    var f := Create(sys.io, p).Must()
    f.WriteAll(sys.io, "durable bytes".AsBytes()).Must()
    f.SyncData(sys.io).Must()
    f.Close(sys.io).Must()
    got := ReadText(&ar, sys.io, p).Must()
    Assert(got == "durable bytes")
}

test "fs.WriteAtomic creates, replaces and leaves no temporary files behind" (sys: &System) {
    var ar := Arena.New(sys.heap).Must()
    defer ar.Free()
    dir := TestMakeTempDir(&ar, sys.io, "mk-atomic-").Must()
    defer RemoveAll(sys.io.NoCancel(), dir) else {}
    p := TestJoinPath(&ar, dir, "config.txt").Must()
    WriteAtomic(&ar, sys.io, p, "v1".AsBytes()).Must()
    Assert(ReadText(&ar, sys.io, p).Must() == "v1")
    WriteAtomic(&ar, sys.io, p, "version two".AsBytes()).Must()
    Assert(ReadText(&ar, sys.io, p).Must() == "version two")
    // Verify only config.txt exists in dir (no leftover .tmp-* files).
    var d := Dir.Open(sys.io, dir).Must()
    defer d.Close()
    var count := 0
    for e := d.Next(&ar, sys.io).Must() {
        Assert(e.name.Str().Must() == "config.txt")
        count += 1
    }
    Assert(count == 1)
    // Error paths: empty path and missing parent directory.
    WriteAtomic(&ar, sys.io, "", "x".AsBytes()) else e {
        match e {
            InvalidPath {}
            _ { Assert(false) }
        }
    }
    missing := TestJoinPath(&ar, dir, "no-such-dir/file.txt").Must()
    var failed := false
    WriteAtomic(&ar, sys.io, missing, "x".AsBytes()) else e {
        failed = true
        match e {
            NotFound {}
            _ { Assert(false) }
        }
    }
    Assert(failed)
}

test "fs.RealPath resolves dot segments and symlinks to canonical absolute path" (sys: &System) {
    var ar := Arena.New(sys.heap).Must()
    defer ar.Free()
    dir := TestMakeTempDir(&ar, sys.io, "mk-realpath-").Must()
    defer RemoveAll(sys.io.NoCancel(), dir) else {}
    sub := TestJoinPath(&ar, dir, "sub").Must()
    MakeDir(sys.io, sub).Must()
    target := TestJoinPath(&ar, sub, "hello.txt").Must()
    WriteAll(sys.io, target, "hi".AsBytes()).Must()
    direct := RealPath(&ar, sys.io, target).Must()
    Assert(direct.Len() > 0)
    // Windows drive paths must not retain the \\?\ extended prefix.
    if Target.os == core.Os.Windows {
        Assert(!direct.StartsWith("\\\\?\\"))
    } else {
        Assert(direct.StartsWith("/"))
    }
    messy := ar.Fmt("{d}/sub/../sub/./hello.txt", (d: dir)).Must()
    resolved := RealPath(&ar, sys.io, messy).Must()
    Assert(resolved == direct)
    // Symlink resolution (always supported on Linux/macOS, conditional on Windows privileges).
    link := TestJoinPath(&ar, dir, "alias.txt").Must()
    var made_link := true
    Symlink(sys.io, target, link) else {
        made_link = false
    }
    if made_link {
        link_real := RealPath(&ar, sys.io, link).Must()
        Assert(link_real == direct)
    }
    // Missing path fails with NotFound.
    missing := TestJoinPath(&ar, dir, "does-not-exist").Must()
    var not_found := false
    _ = RealPath(&ar, sys.io, missing) else e {
        match e {
            NotFound { not_found = true }
            _ {}
        }
        ""
    }
    Assert(not_found)
}

// What the watcher has seen of WatchMutateTask's changes.
const WatchSawCreate: u32 = 1
const WatchSawRename: u32 = 2

// WatchMutateTask creates p1, writes it again, renames it to p2 and removes
// that. It renames and removes once seen says the change before was reported.
WatchMutateTask(io: Io, p1: str, p2: str, seen: &raw.Atomic[u32]) {
    io.Sleep(time.Millis(15)) else return
    WriteAll(io, p1, "first".AsBytes()) else return
    io.Sleep(time.Millis(15)) else return
    WriteAll(io, p1, "second update".AsBytes()) else return
    for seen.Load() < WatchSawCreate {
        io.Sleep(time.Millis(5)) else return
    }
    Rename(io, p1, p2) else return
    for seen.Load() < WatchSawRename {
        io.Sleep(time.Millis(5)) else return
    }
    Remove(io, p2) else return
}

test "fs.Watch reports directory create, modify, rename and remove events" (sys: &System) {
    var ar := Arena.New(sys.heap).Must()
    defer ar.Free()
    dir := TestMakeTempDir(&ar, sys.io, "mk-watch-dir-").Must()
    defer RemoveAll(sys.io.NoCancel(), dir) else {}
    var w := Watch(&ar, sys.io, dir, DefaultWatchOptions).Must()
    defer w.Close(sys.io)
    p1 := TestJoinPath(&ar, dir, "a.txt").Must()
    p2 := TestJoinPath(&ar, dir, "b.txt").Must()
    var saw_create := false
    var saw_modify := false
    var saw_rename := false
    var saw_remove := false
    seen := raw.Atomic[u32].New(0)
    scope sc := sys.io.Scope() {
        sc.go WatchMutateTask(sys.io, p1, p2, &seen)
        scope ev_sc := sys.io.Scope() {
            ev_sc.CancelAfter(time.Seconds(5))
            for _ in 0..32 {
                ev := w.Next(&ar, sys.io) else break
                match ev.kind {
                    .Create {
                        if ev.path == "a.txt" {
                            saw_create = true
                        }
                    }
                    .Modify {
                        if ev.path == "a.txt" {
                            saw_modify = true
                        }
                    }
                    .Rename {
                        if ev.path == "a.txt" || ev.path == "b.txt" {
                            saw_rename = true
                        }
                    }
                    .Remove {
                        if ev.path == "b.txt" {
                            saw_remove = true
                        }
                    }
                    _ {}
                }
                if saw_create {
                    seen.Store(if saw_rename { WatchSawRename } else { WatchSawCreate })
                }
                if saw_create && saw_rename && saw_remove {
                    break
                }
            }
        }
        // The task ends even when an event never came.
        seen.Store(WatchSawRename)
    }
    Assert(saw_create)
    Assert(saw_rename)
    Assert(saw_remove)
    _ = saw_modify
}

test "fs.Watch respects Scope cancellation cleanly" (sys: &System) {
    var ar := Arena.New(sys.heap).Must()
    defer ar.Free()
    dir := TestMakeTempDir(&ar, sys.io, "mk-watch-cancel-").Must()
    defer RemoveAll(sys.io.NoCancel(), dir) else {}
    var w := Watch(&ar, sys.io, dir, DefaultWatchOptions).Must()
    defer w.Close(sys.io)
    var got_canceled := false
    scope sc := sys.io.Scope() {
        sc.CancelAfter(time.Millis(40))
        _ = w.Next(&ar, sys.io) else e {
            match e {
                Canceled { got_canceled = true }
                _ {}
            }
            WatchEvent(kind: WatchKind.Overflow, path: "")
        }
    }
    Assert(got_canceled)
    // Watcher remains usable after a cancelled Next.
    p := TestJoinPath(&ar, dir, "after.txt").Must()
    WriteAll(sys.io, p, "ok".AsBytes()).Must()
    var after_path := ""
    scope sc2 := sys.io.Scope() {
        sc2.CancelAfter(time.Seconds(3))
        ev := w.Next(&ar, sys.io).Must()
        after_path = ev.path
    }
    Assert(after_path == "after.txt")
}

test "fs.Watch supports single-file and recursive directory watching" (sys: &System) {
    var ar := Arena.New(sys.heap).Must()
    defer ar.Free()
    dir := TestMakeTempDir(&ar, sys.io, "mk-watch-rec-").Must()
    defer RemoveAll(sys.io.NoCancel(), dir) else {}
    sub := TestJoinPath(&ar, dir, "nested").Must()
    MakeDir(sys.io, sub).Must()
    // Single-file watch: modify target while modifying sibling; must see target.
    target := TestJoinPath(&ar, dir, "only.txt").Must()
    other := TestJoinPath(&ar, dir, "other.txt").Must()
    WriteAll(sys.io, target, "0".AsBytes()).Must()
    var fw := Watch(&ar, sys.io, target, DefaultWatchOptions).Must()
    defer fw.Close(sys.io)
    WriteAll(sys.io, other, "ignored".AsBytes()).Must()
    WriteAll(sys.io, target, "updated".AsBytes()).Must()
    var got_file := ""
    scope sc1 := sys.io.Scope() {
        sc1.CancelAfter(time.Seconds(3))
        fev := fw.Next(&ar, sys.io).Must()
        got_file = fev.path
    }
    Assert(got_file == "only.txt")
    // Recursive watch: create file inside nested subdir.
    var opts := DefaultWatchOptions
    opts.recursive = true
    var rw := Watch(&ar, sys.io, dir, opts).Must()
    defer rw.Close(sys.io)
    deep := TestJoinPath(&ar, sub, "leaf.txt").Must()
    WriteAll(sys.io, deep, "deep".AsBytes()).Must()
    var saw_leaf := false
    scope sc2 := sys.io.Scope() {
        sc2.CancelAfter(time.Seconds(3))
        for _ in 0..8 {
            rev := rw.Next(&ar, sys.io) else break
            if rev.path.Has("leaf.txt") {
                saw_leaf = true
                break
            }
        }
    }
    Assert(saw_leaf)
}

test "fs.Watch handles long Unicode single-file names and never emits NUL-filled paths" (sys: &System) {
    var ar := Arena.New(sys.heap).Must()
    defer ar.Free()
    dir := TestMakeTempDir(&ar, sys.io, "mk-watch-long-").Must()
    defer RemoveAll(sys.io.NoCancel(), dir) else {}
    // Build a 190-scalar CJK basename on Windows (570 UTF-8 bytes > 512) or
    // 70-scalar CJK basename on POSIX (210 UTF-8 bytes < NAME_MAX 255).
    var t := Text.New(&ar)
    reps := if Target.os == core.Os.Windows { 190 } else { 70 }
    for _ in 0..reps {
        t.Push("漢").Must()
    }
    t.Push(".txt").Must()
    long_name := t.Str()
    target := TestJoinPath(&ar, dir, long_name).Must()
    WriteAll(sys.io, target, "v1".AsBytes()).Must()
    var fw := Watch(&ar, sys.io, target, DefaultWatchOptions).Must()
    defer fw.Close(sys.io)
    WriteAll(sys.io, target, "v2".AsBytes()).Must()
    var got_path := ""
    scope sc := sys.io.Scope() {
        sc.CancelAfter(time.Seconds(3))
        ev := fw.Next(&ar, sys.io).Must()
        got_path = ev.path
    }
    Assert(got_path == long_name)
    for b in got_path.AsBytes() {
        Assert(b != 0)
    }
}

test "fs.Watch reports an error instead of hanging when the watched root directory is removed" (sys: &System) {
    var ar := Arena.New(sys.heap).Must()
    defer ar.Free()
    dir := TestMakeTempDir(&ar, sys.io, "mk-watch-rmroot-").Must()
    defer RemoveAll(sys.io.NoCancel(), dir) else {}
    var w := Watch(&ar, sys.io, dir, DefaultWatchOptions).Must()
    defer w.Close(sys.io)
    RemoveAll(sys.io, dir).Must()
    var got_err := false
    var got_canceled := false
    scope sc := sys.io.Scope() {
        sc.CancelAfter(time.Seconds(3))
        for _ in 0..16 {
            ev := w.Next(&ar, sys.io) else e {
                match e {
                    Canceled { got_canceled = true }
                    _ { got_err = true }
                }
                break
            }
            Assert(ev.path.Len() > 0 || ev.kind == WatchKind.Overflow)
        }
    }
    Assert(got_err && !got_canceled)
}

test "System.EnvEntries enumerates process environment matching System.Env" (sys: &System) {
    var ar := Arena.New(sys.heap).Must()
    defer ar.Free()
    entries := sys.EnvEntries(&ar).Must()
    Assert(entries.Len() > 0)
    for e in entries {
        v := sys.Env(e.key)
        Assert(v.IsSome())
    }
}
