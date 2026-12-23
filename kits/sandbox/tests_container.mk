// Why: a container is of use only if Windows really takes the profile, the
// access lists and the job, and if a killed run leaves nothing that stops
// the next one.
// What: the life of a profile, a run that ends by itself, a run ended by each
// of its bounds, processor time without the time spent waiting, and bytes
// written to a file that nobody can find.
// tests/programs/sandboxwindows tries to break out.
// How: each test holds a lock on its own fixed profile name, reports a
// mismatch as an error instead of a panic, and removes profile and directory
// before it asserts. The confined program is this test executable, started
// again with a mode after the test's index.

import confine
import src.confine.record
import std.fs
import std.proc
import std.simd
import std.time

error Unexpected

// A test that hangs is cancelled before mk test ends it at 60 s, because an
// ended test cannot remove its profile.
const PatienceSeconds: i64 = 45

// What a program writes to a file whose name is gone.
const HiddenBytes: int = 32 << 20

type LiveError = Error | NotConfined | Unexpected | fs.Error | proc.Error | ReadError | WriteError

// Live is what a test body works with: a profile name that is its own and
// a path at which nothing exists.
struct Live {
    name: str
    dir: str
}

// IsThere is whether anything is at path.
IsThere(io: Io, path: str): bool {
    _ = fs.Stat(io, path) else return false
    return true
}

// Expect names on the test's output what does not hold.
Expect(sys: &System, ok: bool, what: str): Unexpected|WriteError!void {
    if !ok {
        try sys.Print("expected {what}\n", (what))
        fail Unexpected
    }
}

AssertUnsupported(a: &Arena, io: Io, name: str) {
    match RegisterAppContainer(a, io, name) {
        ok(_) { Assert(false) }
        err(e) { Assert(IsUnsupportedTargetErr(e)) }
    }
    match DeriveAppContainer(a, io, name) {
        ok(_) { Assert(false) }
        err(e) { Assert(IsUnsupportedTargetErr(e)) }
    }
    match RemoveAppContainer(a, io, name) {
        ok(_) { Assert(false) }
        err(e) { Assert(IsUnsupportedTargetErr(e)) }
    }
    match RemoveContainerDirectory(a, io, name) {
        ok(_) { Assert(false) }
        err(e) { Assert(IsUnsupportedTargetErr(e)) }
    }
    container := AppContainer(name, sid: "S-1-15-2-1", residue: false)
    match container.Folder(a, io) {
        ok(_) { Assert(false) }
        err(e) { Assert(IsUnsupportedTargetErr(e)) }
    }
    match container.CreateDirectory(a, io, name, Grant.Read) {
        ok(_) { Assert(false) }
        err(e) { Assert(IsUnsupportedTargetErr(e)) }
    }
    command := NewConfinedCommand("C:\\t.exe", NoText, NoText, "C:\\")
    match container.Run(a, io, &command, DefaultConfinedLimits(), b"") {
        ok(_) { Assert(false) }
        err(UnsupportedTarget) {}
        err(_) { Assert(false) }
    }
}

test "Sandbox removal reports a directory that had to stay" {
    CheckLocked(0).Must()
    match CheckLocked(1) {
        ok(_) { Assert(false) }
        err(OsFailed(code, ..)) { Assert(code == ErrorAccessDenied) }
    }
    Assert(!Registered("a", "b", 0).HasResidue() && Registered("a", "b", 1).HasResidue())
}

// WithLive runs body, then removes the profile and the directory whatever
// came of it. Without containers it only checks that each call says so.
WithLive(sys: &System, name: str, body: fn(&System, &Live): LiveError!void) {
    a := sys.arena
    if !Current.Supports(Facility.AppContainer) {
        AssertUnsupported(a, sys.io, name)
        return
    }
    temp := fs.TempDir(a, sys.io).Must()
    dir := a.Fmt("{temp}\\{name}", (temp, name)).Must()
    var shared := fs.DefaultOptions
    shared.write = true
    shared.create = true
    lock := fs.OpenWith(sys.io, a.Fmt("{dir}.lock", (dir)).Must(), shared).Must()
    defer lock.Abandon()
    lock.Lock(sys.io, fs.LockMode.Exclusive).Must()
    RemoveContainerDirectory(a, sys.io, dir).Must()
    var held := true
    scope s := sys.io.Scope() {
        s.CancelAfter(time.Seconds(PatienceSeconds))
        body(sys, &Live(name, dir)) else e {
            sys.Print("{name}: {e}\n", (name, e)).Must()
            held = false
        }
    }
    RemoveAppContainer(a, sys.io, name).Must()
    RemoveContainerDirectory(a, sys.io, dir).Must()
    Assert(held)
}

// Staged is a registered profile and this executable where it may run.
struct Staged {
    container: AppContainer
    exe: str
}

// Stage registers the profile and puts this executable where it may run.
Stage(sys: &System, live: &Live): LiveError!Staged from sys, live {
    a := sys.arena
    container := try RegisterAppContainer(a, sys.io, live.name)
    try container.CreateDirectory(a, sys.io, live.dir, Grant.Read)
    exe := try a.Fmt("{dir}\\child.exe", (dir: live.dir))
    _ = try fs.Copy(sys.io, try proc.Executable(a, sys.io), exe)
    return Staged(container, exe)
}

// RunMode runs this executable in the container with mode and input.
RunMode(
    sys: &System,
    live: &Live,
    container: &AppContainer,
    exe: str,
    mode: str,
    limits: ConfinedLimits,
    input: []u8,
): LiveError!ConfinedResult from sys {
    a := sys.arena
    args: [3]str = [sys.args[1], mode, "two words"]
    env: [2]str = [
        try a.Fmt("LOCALAPPDATA={v}", (v: sys.Env("LOCALAPPDATA") else { "" })),
        "GREETING=hello",
    ]
    command := NewConfinedCommand(exe, &args, &env, live.dir)
    return try container.Run(a, sys.io, &command, limits, input)
}

// ActConfined is the program in the container.
ActConfined(sys: &System): LiveError!void {
    mode := sys.args[2]
    var out := sys.Stdout()
    var errors := sys.Stderr()
    if mode == "echo" {
        var input := sys.Stdin()
        var buf: [4096]u8 = [0; 4096]
        for {
            n := try input.Read(mut buf)
            if n == 0 {
                break
            }
            try out.Bytes(buf[0..n])
        }
        try Print(mut errors, "{g} {x}", (g: sys.Env("GREETING") else { "" }, x: sys.args[3]))
        try out.Flush()
        try errors.Flush()
        proc.Exit(7)
    }
    if mode == "settle" {
        folder := sys.Env("LOCALAPPDATA") else { "" }
        try fs.WriteAll(sys.io, try sys.arena.Fmt("{folder}\\mine.txt", (folder)), b"settled")
        try out.Str(folder)
        try out.Flush()
        proc.Exit(0)
    }
    if mode == "deaf" {
        proc.Exit(3)
    }
    if mode.StartsWith("hide") {
        try Hide(sys, mode)
        proc.Exit(0)
    }
    if mode == "mark" {
        try fs.WriteAll(sys.io, sys.args[3], b"ran")
        proc.Exit(0)
    }
    if mode == "eat" {
        for {
            _ = try sys.arena.Slice[u8](1 << 20)
        }
    }
    if mode == "panic" {
        Panic("asked to")
    }
    var turns: u64 = 1
    for mode == "spin" && turns != 0 {
        turns = turns +% 2
    }
    block: [4096]u8 = [b'x'; 4096]
    for mode == "flood" {
        try out.Bytes(&block)
    }
    for mode == "flood errors" {
        try errors.Bytes(&block)
    }
    for {
        try sys.io.Sleep(time.Seconds(1))
    }
}

// Hide deletes a file that it holds open and writes to it: HiddenBytes, or
// without end in the same place. "hide and wait" then says that it is done and
// keeps the file open until it is told to go.
Hide(sys: &System, mode: str): LiveError!void {
    a := sys.arena
    io := sys.io
    folder := sys.Env("LOCALAPPDATA") else { "" }
    path := try a.Fmt("{folder}\\hidden.bin", (folder))
    file := try fs.Create(io, path)
    defer file.Abandon()
    try fs.Remove(io, path)
    if IsThere(io, path) {
        fail Unexpected
    }
    block := try a.Slice[u8](1 << 20)
    var at := 0
    for at < HiddenBytes {
        n := try file.WriteAt(io, i64(at), block[..])
        at += if mode == "hide without end" { 0 } else { n }
    }
    if mode == "hide and wait" {
        try fs.WriteAll(io, try a.Fmt("{folder}\\done", (folder)), b"")
        for !IsThere(io, try a.Fmt("{folder}\\go", (folder))) {
            try io.Sleep(time.Millis(10))
        }
    }
}

test "Sandbox containers register again over a stale profile and disappear" (sys: &System) {
    WithLive(sys, "mk-sandbox-test-profile", ProfileLife)
}

ProfileLife(sys: &System, live: &Live): LiveError!void {
    a := sys.arena
    io := sys.io
    first := try RegisterAppContainer(a, io, live.name)
    try Expect(sys, first.Name() == live.name, "the name")
    try Expect(sys, first.Sid().StartsWith("S-1-15-2-"), "a container SID")
    derived := try DeriveAppContainer(a, io, live.name)
    try Expect(sys, derived.Sid() == first.Sid(), "the derived SID")
    // What a killed run leaves: the profile, with a file in its folder.
    folder := (try derived.Folder(a, io)) else fail Unexpected
    left := try a.Fmt("{folder}\\left.txt", (folder))
    try fs.WriteAll(io, left, b"stale")
    again := try RegisterAppContainer(a, io, live.name)
    try Expect(sys, again.Sid() == first.Sid(), "the SID after registering again")
    try Expect(sys, !IsThere(io, left), "a cleared profile folder")
    try Expect(sys, !first.HasResidue() && !again.HasResidue(), "no residue")
    try again.CreateDirectory(a, io, live.dir, Grant.Modify)
    try fs.WriteAll(io, try a.Fmt("{dir}\\mine.txt", (dir: live.dir)), b"mine")
    match again.CreateDirectory(a, io, live.dir, Grant.Read) {
        ok(_) { try Expect(sys, false, "a refusal to change a directory that exists") }
        err(e) { try Expect(sys, IsOsCode(e, 183), "code 183") }
    }
    try RemoveAppContainer(a, io, live.name)
    try Expect(sys, (try again.Folder(a, io)).IsNone(), "no folder without a profile")
    try Expect(sys, !IsThere(io, folder), "a removed profile folder")
    whole := folder[..folder.Len() - "\\AC".Len()]
    try Expect(sys, whole.EndsWith(live.name) && !IsThere(io, whole), "nothing of the profile")
    try RemoveAppContainer(a, io, live.name)
    // The directory is the caller's and outlives the profile.
    try Expect(sys, IsThere(io, live.dir), "the caller's directory")
    // One that is only below it was not made by CreateDirectory.
    inner := try a.Fmt("{dir}\\inner", (dir: live.dir))
    try fs.MakeDirAll(io, inner)
    for path in [
        inner,
        try a.Fmt("{inner}\\..", (inner)),
        try a.Fmt("{dir}\\mine.txt", (dir: live.dir)),
    ] {
        match RemoveContainerDirectory(a, io, path) {
            ok(_) { try Expect(sys, false, "a refusal to remove a wrong path") }
            err(InvalidRule(..)) {}
            err(_) { try Expect(sys, false, "a refusal and no failure") }
        }
        try Expect(sys, IsThere(io, inner) && IsThere(io, path), "nothing removed")
    }
}

IsOsCode(e: Error, want: i64): bool {
    return match e {
        OsFailed(code, ..) { code == want }
        _ { false }
    }
}

test "Sandbox containers run a program with its input, output and exit code" (sys: &System) {
    if sys.args.Len() > 2 {
        ActConfined(sys).Must()
    }
    WithLive(sys, "mk-sandbox-test-run", CleanRuns)
}

CleanRuns(sys: &System, live: &Live): LiveError!void {
    a := sys.arena
    Staged(container, exe) := try Stage(sys, live)
    var limits := DefaultConfinedLimits()
    limits.wall = time.Seconds(30)
    // Empty, one byte, past the pipe's buffer, and exactly at both bounds.
    for size in [0, 1, 200_000, limits.output_bytes] {
        input := try a.Slice[u8](size)
        for i in 0..size {
            input[i] = Trunc[u8](i * 7 + i / 251)
        }
        r := try RunMode(sys, live, &container, exe, "echo", limits, input[..])
        try Expect(sys, (try a.Fmt("{e}", (e: r.end))) == "exited 7", "exit code 7")
        try Expect(sys, simd.Equal(r.output, input[..]), "the input back")
        try Expect(sys, simd.Equal(r.errors, b"hello two words"), "the variable and the argument")
        try Expect(sys, r.peak_memory_bytes > 0, "a peak")
        try Expect(sys, r.peak_memory_bytes <= limits.memory_bytes, "a peak within the limit")
        try Expect(sys, r.elapsed.Nanos() > 0, "the time")
        streams := Cast[u64](r.output.Len() + r.errors.Len())
        try Expect(sys, r.written_bytes == streams, "both streams counted and nothing else")
    }
    settled := try RunMode(sys, live, &container, exe, "settle", limits, b"")
    folder := (try container.Folder(a, sys.io)) else fail Unexpected
    try Expect(sys, simd.Equal(settled.output, folder.AsBytes()), "the folder the program sees")
    mine := try fs.ReadBytes(a, sys.io, try a.Fmt("{folder}\\mine.txt", (folder)))
    try Expect(sys, simd.Equal(mine, b"settled"), "what the program left in it")
    // More input than the pipe holds, for a program that reads none of it.
    unread := try a.Slice[u8](limits.input_bytes)
    deaf := try RunMode(sys, live, &container, exe, "deaf", limits, unread[..])
    try Expect(sys, (try a.Fmt("{e}", (e: deaf.end))) == "exited 3", "exit code 3")
    // Windows opens the program itself with the rights of this process. The
    // greatest bounds that a preview takes are fine for a run as well.
    own := try proc.Executable(a, sys.io)
    limits.wall = time.Nanos(0x7FFF_FFFF_FFFF_FFFF)
    limits.memory_bytes = 0xFFFF_FFFF_FFFF_FFFF
    limits.processes = 0xFFFF_FFFF
    r := try RunMode(sys, live, &container, own, "deaf", limits, b"")
    try Expect(sys, (try a.Fmt("{e}", (e: r.end))) == "exited 3", "a program without a grant")
    try CleanRefusals(sys, live, &container, exe)
}

// CleanRefusals are the errors of a run that never starts.
CleanRefusals(sys: &System, live: &Live, container: &AppContainer, exe: str): LiveError!void {
    a := sys.arena
    limits := DefaultConfinedLimits()
    big := try a.Slice[u8](limits.input_bytes + 1)
    match RunMode(sys, live, container, exe, "echo", limits, big[..]) {
        ok(_) { try Expect(sys, false, "a refusal of too much input") }
        err(InvalidRule) {}
        err(e) { fail e }
    }
    missing := try a.Fmt("{exe}.exe", (exe))
    try RefusedAs(sys, live, container, missing, 2)
    nowhere := Live(name: live.name, dir: missing)
    try RefusedAs(sys, &nowhere, container, exe, 267)
    try RemoveAppContainer(a, sys.io, live.name)
    try RefusedAs(sys, live, container, exe, 2)
}

// RefusedAs expects Windows to refuse to start exe with this code.
RefusedAs(
    sys: &System,
    live: &Live,
    container: &AppContainer,
    exe: str,
    want: i64,
): LiveError!void {
    match RunMode(sys, live, container, exe, "echo", DefaultConfinedLimits(), b"") {
        ok(_) { try Expect(sys, false, "a refusal to start") }
        err(OsFailed(code, op)) {
            try sys.Print("{op} answered {code}\n", (op, code))
            try Expect(sys, code == want, "another code")
        }
        err(e) { fail e }
    }
}

test "Sandbox containers never run a program that lacks a restriction" (sys: &System) {
    if sys.args.Len() > 2 {
        ActConfined(sys).Must()
    }
    WithLive(sys, "mk-sandbox-test-unrun", UnrunMismatch)
}

// UnrunMismatch asks for one process and hands over a job that allows two.
// The program would leave a file. The same start with the right job does.
UnrunMismatch(sys: &System, live: &Live): LiveError!void {
    a := sys.arena
    io := sys.io
    Staged(container, exe) := try Stage(sys, live)
    out := try a.Fmt("{dir}\\out", (dir: live.dir))
    try container.CreateDirectory(a, io, out, Grant.Modify)
    mark := try a.Fmt("{out}\\mark.txt", (out))
    args: [3]str = [sys.args[1], "mark", mark]
    env: [1]str = [try a.Fmt("LOCALAPPDATA={v}", (v: sys.Env("LOCALAPPDATA") else { "" }))]
    command := NewConfinedCommand(exe, &args, &env, live.dir)
    plan := try Current.PreviewConfined(a, &command, DefaultConfinedLimits())
    token := try CreateRestrictedToken(
        io,
        TokenDisableMaxPrivilege | TokenLua,
        IntegrityLow,
        false,
    )
    defer { _ = token.Close(io) }
    counts: [2]u32 = [2, 1]
    for processes in counts {
        var given := plan.job
        given.active_process_limit = processes
        job := try CreateJob(a, io, "", given)
        defer { _ = job.Close(io) }
        request := RequestOf(&container, &command, &plan, &job, &token)
        var rule := ""
        match LaunchChecked(a, io, &request, &job, plan.job) {
            ok(started) {
                var child := started
                defer child.Close()
                _ = child.Supervise(
                    io,
                    b"",
                    mut (try a.Slice[u8](9))[..],
                    mut (try a.Slice[u8](9))[..],
                    20_000_000_000,
                    none,
                    none,
                ) else e fail Lift(e)
            }
            err(NotConfined(rule: missing)) { rule = missing }
            err(e) { fail e }
        }
        try Expect(sys, rule == (if processes == 2 { "process count" } else { "" }), "the rule")
        try Expect(sys, IsThere(io, mark) == (processes == 1), "a mark only from the right job")
    }
    try fs.Remove(io, mark)
    // This job lets its processes live, so only Close can end the child.
    var loose := plan.job
    loose.kill_on_job_close = false
    job := try CreateJob(a, io, "", loose)
    defer { _ = job.Close(io) }
    request := RequestOf(&container, &command, &plan, &job, &token)
    try LaunchAndClose(a, io, &request)
    try Expect(sys, !IsThere(io, mark), "no mark from a child that nobody resumed")
    // Windows refuses to delete the file of a program that still runs.
    for {
        fs.Remove(io, exe) else {
            try io.Sleep(time.Millis(10))
            continue
        }
        break
    }
}

// LaunchAndClose gives a child a second in which it could run if it had been
// started, and ends it.
LaunchAndClose(a: &Arena, io: Io, request: &record.Request): LiveError!void {
    child := confine.Launch(a, io, request) else e fail Lift(e)
    defer child.Close()
    try io.Sleep(time.Seconds(1))
}

test "Sandbox containers end a program at each bound and say which" (sys: &System) {
    if sys.args.Len() > 2 {
        ActConfined(sys).Must()
    }
    WithLive(sys, "mk-sandbox-test-bounds", BoundedRuns)
}

BoundedRuns(sys: &System, live: &Live): LiveError!void {
    a := sys.arena
    Staged(container, exe) := try Stage(sys, live)
    var limits := DefaultConfinedLimits()
    limits.wall = time.Seconds(30)
    limits.memory_bytes = 64 << 20
    limits.output_bytes = 100_000
    limits.error_bytes = 50_000
    ends := ["output limit", "error limit", "memory", "exited 101"]
    for i, mode in ["flood", "flood errors", "eat", "panic"] {
        r := try RunMode(sys, live, &container, exe, mode, limits, b"")
        said := try a.Fmt("{e}", (e: r.end))
        if said != ends[i] {
            try sys.Print("{mode} ended with {said}\n", (mode, said))
            try Expect(sys, false, "another end")
        }
        try Expect(
            sys,
            (mode == "flood") == (r.output.Len() == limits.output_bytes),
            "output to its bound",
        )
        try Expect(
            sys,
            (mode == "flood errors") == (r.errors.Len() == limits.error_bytes),
            "errors to their bound",
        )
    }
    limits.wall = time.Millis(300)
    late := try RunMode(sys, live, &container, exe, "wait", limits, b"")
    try Expect(sys, (try a.Fmt("{e}", (e: late.end))) == "deadline", "a deadline")
    try Expect(sys, late.elapsed.Nanos() >= limits.wall.Nanos(), "the whole time to run")
    limits.wall = time.Seconds(30)
    millis: [2]i64 = [300, 0]
    for after in millis {
        scope s := sys.io.Scope() {
            s.CancelAfter(time.Millis(after))
            r := try RunMode(sys, live, &container, exe, "wait", limits, b"")
            try Expect(sys, (try a.Fmt("{e}", (e: r.end))) == "canceled", "a cancellation")
        }
    }
}

test "Sandbox containers bound the processor time of a program and not its waiting" (sys: &System) {
    if sys.args.Len() > 2 {
        ActConfined(sys).Must()
    }
    WithLive(sys, "mk-sandbox-test-processor", BusyRuns)
}

BusyRuns(sys: &System, live: &Live): LiveError!void {
    a := sys.arena
    Staged(container, exe) := try Stage(sys, live)
    var limits := DefaultConfinedLimits()
    limits.wall = time.Seconds(30)
    // Silent, so nothing but the time brings Run to look.
    most := time.Millis(200)
    limits.processor = some(most)
    busy := try RunMode(sys, live, &container, exe, "spin", limits, b"")
    try Expect(sys, (try a.Fmt("{e}", (e: busy.end))) == "processor limit", "an end to it")
    try Expect(sys, busy.processor.Nanos() > most.Nanos(), "a count past the limit")
    // It waits for longer than it may work, and the wait does not count.
    limits.wall = time.Millis(1500)
    limits.processor = some(time.Seconds(1))
    idle := try RunMode(sys, live, &container, exe, "wait", limits, b"")
    try Expect(sys, (try a.Fmt("{e}", (e: idle.end))) == "deadline", "a program that only waits")
    try Expect(sys, idle.elapsed.Nanos() >= limits.wall.Nanos(), "the whole time to run")
    try Expect(sys, idle.processor.Nanos() < idle.elapsed.Nanos(), "less work than time")
}

test "Sandbox containers count and bound what is written to a file without a name" (sys: &System) {
    if sys.args.Len() > 2 {
        ActConfined(sys).Must()
    }
    WithLive(sys, "mk-sandbox-test-written", HiddenRuns)
}

HiddenRuns(sys: &System, live: &Live): LiveError!void {
    a := sys.arena
    io := sys.io
    Staged(container, exe) := try Stage(sys, live)
    folder := (try container.Folder(a, io)) else fail Unexpected
    var limits := DefaultConfinedLimits()
    limits.wall = time.Seconds(30)
    // The program holds the file with all its bytes while its folder is read.
    var seen: i64 = -1
    scope s := io.Scope() {
        s.go LookInside(sys.heap, io, folder, mut seen)
        r := try RunMode(sys, live, &container, exe, "hide and wait", limits, b"")
        try Expect(sys, (try a.Fmt("{e}", (e: r.end))) == "exited 0", "a program that hides bytes")
        try Expect(sys, r.written_bytes == Cast[u64](HiddenBytes), "every hidden byte")
    }
    try Expect(sys, seen == 0, "a folder in which none of them is seen")
    // Exactly the bound is allowed. One byte more is not, also when the program
    // has ended before anyone looked.
    ends := ["exited 0", "write limit"]
    for over, want in ends {
        limits.written_bytes = some(Cast[u64](HiddenBytes - over))
        r := try RunMode(sys, live, &container, exe, "hide", limits, b"")
        try Expect(sys, (try a.Fmt("{e}", (e: r.end))) == want, want)
        try Expect(sys, r.written_bytes == Cast[u64](HiddenBytes), "the whole count")
    }
    limits.written_bytes = some(Cast[u64](HiddenBytes))
    endless := try RunMode(sys, live, &container, exe, "hide without end", limits, b"")
    try Expect(sys, (try a.Fmt("{e}", (e: endless.end))) == "write limit", "an end to it")
    try Expect(sys, endless.written_bytes > Cast[u64](HiddenBytes), "a count past the limit")
    // A limit of nothing lets a silent program end, and one byte is too many.
    limits.written_bytes = some(0)
    silent := try RunMode(sys, live, &container, exe, "deaf", limits, b"")
    try Expect(
        sys,
        (try a.Fmt("{e}", (e: silent.end))) == "exited 3",
        "a program that writes nothing",
    )
    loud := try RunMode(sys, live, &container, exe, "echo", limits, b"")
    try Expect(sys, (try a.Fmt("{e}", (e: loud.end))) == "write limit", "a stream that counts")
}

// LookInside waits for the program to say that it is done, adds up the files
// in its folder and lets it go. seen stays -1 when it could not look.
LookInside(h: &Heap, io: Io, folder: str, seen: mut i64) {
    var a := Arena.New(h) else return
    defer a.Free()
    done := a.Fmt("{folder}\\done", (folder)) else return
    for !IsThere(io, done) {
        io.Sleep(time.Millis(10)) else return
    }
    *seen = SizeBelow(&a, io, folder) else { -1 }
    fs.WriteAll(io, a.Fmt("{folder}\\go", (folder)) else return, b"") else return
}

SizeBelow(a: &Arena, io: Io, folder: str): LiveError!i64 {
    var total: i64 = 0
    var dir := try fs.Dir.Open(io, folder)
    defer dir.Close()
    for entry := (try dir.Next(a, io)) {
        name := entry.name.Str() else fail Unexpected
        info := try fs.Stat(io, try a.Fmt("{folder}\\{name}", (folder, name)))
        total += if info.kind == fs.Kind.File { info.size } else { 0 }
    }
    return total
}
