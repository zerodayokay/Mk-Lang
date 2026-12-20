// Why: a supervisor can open an input before it starts a worker. The
// worker can then read its copy even if it cannot resolve the same path.
// What: demo handoff passes an open file to a child. The child can count
// handles without reading or report a reproducible content fingerprint.
// How: lend a file at spawn or, on Linux, a connected Unix stream with
// one file queued. The child never receives the file name.

import std.encoding
import std.fs
import std.hash
import std.net
import std.proc

error Transfer

Handoff(sys: &System, route: str, path: str): Transfer!int {
    info := fs.Stat(sys.io, path) else fail Transfer
    if info.kind != fs.Kind.File { fail Transfer }
    var file := fs.Open(sys.io, path) else fail Transfer
    defer file.Abandon()
    if route == "socket" {
        if Target.os != Os.Linux { fail Transfer }
        return try Queue(sys, &file)
    }
    return try Launch(sys, route, proc.Pass.File(f: &file))
}

// Both ends are connected and the message is queued before the child
// starts. No listening socket remains open while the child runs.
Queue(sys: &System, file: &fs.File): Transfer!int {
    io := sys.io
    a := sys.arena
    var nonce: [16]u8 = [0; 16]
    io.Random(mut nonce) else fail Transfer
    base := fs.TempDir(a, io) else fail Transfer
    token := encoding.HexEncode(a, &nonce) else fail Transfer
    dir := a.Fmt("{base}/procman-{token}", (base, token)) else fail Transfer
    path := a.Fmt("{dir}/input", (dir)) else fail Transfer
    fs.MakeDir(io, dir) else fail Transfer
    defer fs.Remove(io.NoCancel(), dir) else {}
    fs.SetPermissions(io, dir, fs.Permissions(mode: 0o700)) else fail Transfer
    var listener := net.ListenUnix(io, path) else fail Transfer
    defer fs.Remove(io.NoCancel(), path) else {}
    var tx := net.DialUnix(io, path) else {
        listener.Close()
        fail Transfer
    }
    defer tx.Close()
    var rx := listener.Accept(io) else {
        listener.Close()
        fail Transfer
    }
    defer rx.Close()
    listener.Close()
    pass := [net.Pass.File(f: file)]
    tx.SendHandles(io, b"F", &pass) else fail Transfer
    return try Launch(sys, "socket", proc.Pass.Stream(s: &rx))
}

Launch(sys: &System, route: str, handle: proc.Pass): Transfer!int {
    // The empty executable name selects this same program.
    args := ["", "demo", "receive", route]
    handles := [handle]
    var command := proc.DefaultCommand
    command.args = &args
    command.handles = &handles
    (child, stdin, stdout, stderr) := proc.Spawn(sys.arena, sys.io, &command) else fail Transfer
    if p := stdin { p.Close() }
    if p := stdout { p.Close() }
    if p := stderr { p.Close() }
    status := child.Wait(sys.io) else {
        child.Kill() else {}
        _ = child.Wait(sys.io.NoCancel()) else {
            child.Detach()
            fail Transfer
        }
        fail Transfer
    }
    return status.code else { 1 }
}

Discard(a: &Alloc, items: HeapList[net.Passed]) {
    var remaining := items
    for remaining.Len() > 0 { remaining.Pop().Must().Close() }
    remaining.FreeEmpty(a)
}

Receive(sys: &System, route: str): Transfer!int {
    a := sys.heap.Alloc()
    var items := HeapList[net.Passed].New(a)
    onerr Discard(a, items)
    n := proc.Inherited(a, sys.io, mut items) else fail Transfer
    if route == "count" {
        Discard(a, items)
        sys.Print("inherited handles {n}\n", (n)) else fail Transfer
        return 0
    }
    if n != 1 { fail Transfer }
    if route == "socket" {
        match items.Remove(0) {
            .Stream(s) {
                defer s.Close()
                var marker: [1]u8 = [0]
                read := s.RecvHandles(a, sys.io, mut marker, mut items) else fail Transfer
                if read != 1 || marker[0] != b'F' || items.Len() != 1 { fail Transfer }
            }
            .File(f) {
                f.Abandon()
                fail Transfer
            }
            .Listener(l) {
                l.Close()
                fail Transfer
            }
            _ { fail Transfer }
        }
    }
    p := items.Remove(0)
    items.FreeEmpty(a)
    match p {
        .File(f) {
            defer f.Abandon()
            try Fingerprint(sys, &f)
            return 0
        }
        .Stream(s) {
            s.Close()
            fail Transfer
        }
        .Listener(l) {
            l.Close()
            fail Transfer
        }
        _ { fail Transfer }
    }
}

// A fixed seed makes this a repeatable file comparison, never a secret
// or an authentication tag. Keep the storage bounded across all reads.
Fingerprint(sys: &System, file: &fs.File): Transfer!void {
    (size, sum) := try Measure(sys.io, file)
    sys.Print("{size} bytes {sum:x}\n", (size, sum)) else fail Transfer
}

Measure(io: Io, file: &fs.File): Transfer!(size: i64, sum: u64) {
    var state := hash.Sip13State.New(HashKey.Of(0, 0))
    var buf: [4096]u8 = [0; 4096]
    var size: i64 = 0
    for {
        n := file.ReadAt(io, size, mut buf) else fail Transfer
        if n == 0 { break }
        state.Bytes(buf[..n])
        size += i64(n)
    }
    return (size, sum: state.Sum())
}
