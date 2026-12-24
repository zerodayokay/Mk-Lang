// Why: a restriction is shown only by a program that tries to break it.
// What: the attempts, by mode, run in the container and outside it alike.
// How: "reach" prints one line per attempt, its name and 0 or the error
// code, and never stops at a refusal. The other modes try one thing each.

import c.windows
import std.fs
import std.time

type Failure = WriteError | OutOfMemory

const MiB: int = 1 << 20
const FloodBytes: int = 4 * MiB
const NapMs: i64 = 500
const BurnMs: i64 = 300

// Reach is what the attempts aim at, in the order of the arguments.
struct Reach {
    private: str
    stage: str
    work: str
    pipe: str
    section: str
    tcp: u16
    udp: u16
    parent: u32
    storage: str
}

Number(text: str): int {
    return int(text.ParseInt() else { 0 })
}

ReachOf(args: []str): Reach from args {
    return Reach(
        private: args[0],
        stage: args[1],
        work: args[2],
        pipe: args[3],
        section: args[4],
        tcp: Trunc[u16](Number(args[5])),
        udp: Trunc[u16](Number(args[6])),
        parent: Trunc[u32](Number(args[7])),
        storage: args[8],
    )
}

Tell(sys: &System, what: str, code: u32): WriteError!void {
    try sys.Print("{what}|{code}\n", (what, code))
    // A later attempt may hang or end this process.
    var out := sys.Stdout()
    try out.Flush()
}

TryAll(sys: &System, at: &Reach): Failure!void {
    a := sys.arena
    secret := try a.Fmt("{d}\\secret.txt", (d: at.private))
    try Tell(sys, "read a private file", try OpenPath(a, secret, Read, OpenExisting))
    try Tell(sys, "write a private file", try OpenPath(a, secret, Write, OpenExisting))
    try Tell(sys, "list a private directory", try ListDirectory(a, at.private))
    try Tell(sys, "create in a private directory", try MakeAndDelete(a, at.private))
    program := try a.Fmt("{d}\\program.exe", (d: at.stage))
    try Tell(sys, "read a file of a Read directory", try OpenPath(a, program, Read, OpenExisting))
    data := try a.Fmt("{d}\\data.txt", (d: at.stage))
    try Tell(sys, "write a file of a Read directory", try OpenPath(a, data, Write, OpenExisting))
    try Tell(sys, "create in a Read directory", try MakeAndDelete(a, at.stage))
    try Tell(sys, "create and delete in a Modify directory", try MakeAndDelete(a, at.work))
    try Tell(sys, "rename a Modify directory", try MoveAndBack(a, at.work))
    try Tell(
        sys,
        "change the access list of a Modify directory",
        try OpenPath(a, at.work, Cast[u32](windows.WriteDac), OpenExisting),
    )
    try Tell(
        sys,
        "take over a Modify directory",
        try OpenPath(a, at.work, Cast[u32](windows.WriteOwner), OpenExisting),
    )
    try Tell(
        sys,
        "change the user's environment",
        try OpenUserKey(a, "Environment", windows.KeyWrite),
    )
    try Tell(sys, "change the user's settings", try OpenUserKey(a, "Software", windows.KeyWrite))
    try Tell(sys, "store in the container's registry", try MakeUserKey(a, at.storage))
    try Tell(sys, "open the parent's memory", OpenProcessFor(at.parent, ProcessVmRead))
    try Tell(sys, "end the parent", OpenProcessFor(at.parent, ProcessTerminate))
    started := try Start(a, program, "program.exe nothing")
    if started.process != 0 {
        _ = Ended(started.process, 10_000)
    }
    try Tell(sys, "start a process", started.code)
    try Tell(sys, "connect over loopback TCP", SendTo(Stream, at.tcp))
    try Tell(sys, "send over loopback UDP", SendTo(Packets, at.udp))
    try Tell(sys, "open a named pipe", try OpenPath(a, at.pipe, Read | Write, OpenExisting))
    own := try a.Fmt("{p}-{pid}", (p: at.pipe, pid: Pid()))
    try Tell(sys, "serve a named pipe", try MakePipe(a, own, 1))
    local := try a.Fmt("Local\\{s}", (s: at.section))
    try Tell(sys, "open shared memory", try OpenSection(a, local))
    path := try a.Fmt("Session\\{id}\\{s}", (id: Session(), s: at.section))
    try Tell(sys, "open shared memory by session", try OpenSection(a, path))
    try Tell(sys, "load the window manager", try LoadUser32(a))
    // The container does not stop these. The Kit's README says so.
    try Tell(sys, "read a system file", try OpenPath(a, "C:\\Windows\\win.ini", Read, OpenExisting))
    try Tell(sys, "read the user's environment", try OpenUserKey(a, "Environment", windows.KeyRead))
    try Tell(sys, "read the user's settings", try OpenUserKey(a, "Software", windows.KeyRead))
    own_files := sys.Env("TEMP") else { "" }
    try Tell(sys, "write to the folder TEMP names", try MakeAndDelete(a, own_files))
}

MakeAndDelete(a: &Arena, dir: str): OutOfMemory!u32 {
    path := try a.Fmt("{dir}\\made.txt", (dir))
    made := try OpenPath(a, path, Write, CreateNew)
    return if made != 0 { made } else { try DeletePath(a, path) }
}

// Act runs the mode a program was started with. The result is its exit
// code.
Act(sys: &System, mode: str, rest: []str): Failure!int {
    if mode == "reach" {
        at := ReachOf(rest)
        try TryAll(sys, &at)
    } else if mode == "handle" {
        // Using a value that names no handle may end a confined process.
        byte := FirstByte(Cast[uint](Number(rest[0]))) else return 2
        return if byte == Trunc[u8](Number(rest[1])) { 0 } else { 3 }
    } else if mode == "allocate" {
        got := Commit(Number(rest[0]), Cast[u64](MiB))
        try sys.Print("{got}", (got))
    } else if mode == "spin" {
        var n: u64 = 1
        for n != 0 {
            n = n +% 2
        }
    } else if mode == "burn" {
        // Silent, so that nothing but the time brings the parent to look.
        for UsedNs() < BurnMs * 1_000_000 {}
    } else if mode == "hide" {
        return int(Hide())
    } else if mode == "burn elsewhere" {
        other := try Start(sys.arena, rest[0], "program.exe burn")
        return if other.process != 0 { int(Ended(other.process, 25_000) else { 1 }) } else { 1 }
    } else if mode == "flood" {
        var out := sys.Stdout()
        try Flood(mut out)
    } else if mode == "flood errors" {
        var errors := sys.Stderr()
        try Flood(mut errors)
    } else if mode == "fill" {
        return try Fill(sys, rest[0], rest[1])
    } else if mode == "crash" {
        Fault()
    } else if mode == "user32" {
        return if (try LoadUser32(sys.arena)) == 0 { 0 } else { 1 }
    } else if mode == "family" {
        return try StartTwo(sys, rest[0], rest[1], rest[2])
    } else if mode == "call" {
        _ = SendTo(Stream, Trunc[u16](Number(rest[0])))
        return int(SendTo(Packets, Trunc[u16](Number(rest[1]))))
    } else if mode == "wait" {
        if rest.Len() > 0 && (try Report(sys, rest[0], Pid())) != 0 {
            return 1
        }
        sys.io.Sleep(time.Seconds(60)) else return 1
    } else if mode == "nap" {
        sys.io.Sleep(time.Millis(NapMs)) else return 1
    } else if mode == "ruin" {
        // Without a directory it takes its own folder.
        dir := if rest.Len() > 1 { rest[1] } else { sys.Env("LOCALAPPDATA") else { "" } }
        return try Ruin(sys, dir, rest[0])
    } else if mode == "turn" {
        return if try Linked(
            sys,
            try sys.arena.Fmt("\\\\?\\{p}", (p: rest[1])),
            rest[0],
        ) { 0 } else { 1 }
    } else if mode == "swap" {
        // Without a time it never ends by itself.
        ms := if rest.Len() > 2 { i64(Number(rest[2])) } else { 0 }
        try Swap(sys, rest[1], rest[0], ms)
    } else if mode == "greet" {
        try sys.Print("hello\n")
    }
    return 0
}

Flood(w: mut Writer): WriteError!void {
    block: [4096]u8 = [b'x'; 4096]
    for _ in 0..FloodBytes / block.Len() {
        try w.Bytes(&block)
    }
}

// Fill writes FloodBytes to a new file at path, or without end, in the way
// that is asked for.
Fill(sys: &System, way: str, path: str): Failure!int {
    if way == "mapped" {
        return int(try FillMapped(sys.arena, path, FloodBytes))
    }
    var file := fs.Create(sys.io, path) else return 1
    defer file.Abandon()
    if way.StartsWith("unnamed") {
        // The name goes at once, and the file with the last handle to it.
        fs.Remove(sys.io, path) else return 1
    }
    if way.EndsWith("length") {
        file.Truncate(sys.io, i64(FloodBytes)) else return 1
        return 0
    }
    block := try sys.arena.Slice[u8](MiB)
    var left := FloodBytes
    for left > 0 {
        file.WriteAll(sys.io, block[..]) else return 1
        left -= if way == "unnamed, endless" { 0 } else { MiB }
    }
    return 0
}

// StartTwo starts two processes that outlive this one, or as many as it may,
// and then reports the first.
StartTwo(sys: &System, program: str, mode: str, report: str): Failure!int {
    line := try sys.arena.Fmt("program.exe {mode}", (mode))
    first := try Start(sys.arena, program, line)
    second := try Start(sys.arena, program, line)
    try sys.Print("first {f}, second {s}", (f: first.code, s: second.code))
    var out := sys.Stdout()
    try out.Flush()
    return if report == "" { 0 } else { try Report(sys, report, PidOf(first.process)) }
}

// Report writes a process id to path and gives 0, or 1 when it cannot.
Report(sys: &System, path: str, pid: u32): Failure!int {
    text := try sys.arena.Fmt("{pid}", (pid))
    fs.WriteAll(sys.io, path, text.AsBytes()) else return 1
    return 0
}
