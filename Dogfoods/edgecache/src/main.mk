// Why: reproduce gateway decisions from files without external services.
// What: replay, inspect, verify and resume commands with fixed limits.
// How: bound all files before parsing and report errors without echoing
// request bytes, credentials, names, addresses or filesystem paths.

import std.fs
import std.proc

const MaxLines = 4096
const MaxFileBytes = 262144
const MaxRequests = 4096

error Unreadable

/// Run an offline gateway plan or inspect its inputs.
export Main(sys: &System) {
    code := Dispatch(sys)
    if code != 0 {
        proc.Exit(code)
    }
}

Dispatch(sys: &System): int {
    args := sys.args[1..]
    if args.Len() == 2 && args[0] == "replay" {
        text := Load(sys.arena, sys.io, args[1]) else {
            return Refuse(sys, "cannot read plan")
        }
        return Replay(sys, text)
    }
    if args.Len() == 2 && args[0] == "inspect" {
        text := Load(sys.arena, sys.io, args[1]) else {
            return Refuse(sys, "cannot read request")
        }
        return Inspect(sys, text)
    }
    if args.Len() == 3 && args[0] == "resume" {
        return Resume(sys, args[1], args[2])
    }
    if args.Len() == 5 && args[0] == "verify" {
        return Verify(sys, args[1], args[2], args[3], args[4])
    }
    sys.PrintErr("usage: edgecache replay PLAN | inspect REQUEST | verify ROOTS CHAIN HOST EPOCH | resume DIR MODE\n") else {}
    return 2
}

Refuse(sys: &System, message: str): int {
    sys.PrintErr("edgecache: {message}\n", (message)) else {}
    return 1
}

// One extra byte distinguishes a full file from a truncated prefix.
// Read in a loop so short reads and empty files work the same everywhere.
Load(a: &Arena, io: Io, path: str): Unreadable!str from a {
    var f := fs.Open(io, path) else { fail Unreadable }
    defer f.Abandon()
    var dst := a.Slice[u8](MaxFileBytes + 1) else { fail Unreadable }
    var used := 0
    for used < dst.Len() {
        n := f.Read(io, mut dst[used..]) else { fail Unreadable }
        if n == 0 {
            return str.From(dst[..used]) else { fail Unreadable }
        }
        used += n
    }
    fail Unreadable
}

// Reject signs, bases and separators even where the language's general
// numeric parser accepts them. Check the bound before converting to int.
Number(s: str, max: int): ?int {
    if s.Len() == 0 || s.Len() > 10 {
        return none
    }
    for c in s.AsBytes() {
        if c < b'0' || c > b'9' {
            return none
        }
    }
    n := s.ParseInt() else { return none }
    if n > i64(max) {
        return none
    }
    return some(Cast[int](n))
}
