// Why: that a confined program is refused something shows nothing unless the
// same program succeeds outside, and only a live kernel can show either.
//
// What: a parent that runs each attempt of attempts.mk twice, alone and in
// an AppContainer, and prints both answers side by side: files, processes,
// handles, sockets, pipes, shared memory, every bound of a run, what counts as
// written and as processor time, a crash, the death of the supervisor, and a
// clean run at the end.
//
// How: the first process only guards. It holds a lock on the fixed profile
// name, starts this program again for the work, ends all of it when it takes
// too long, and removes the profile and the directory however that ended.
// Where Windows denies a confined program the links that it should leave
// behind, this program makes them, and the output is the same: those checks
// are about the removal.
// An attempt prints 0 or the Windows error code: 5 is access denied, 367 a
// refused child process and 10060 a connection that nobody answered.
// Expected output: sandboxwindows.out.

import sandbox
import std.fs
import std.net
import std.proc
import std.time

const Profile: str = "mk-sandbox-test-program"
const Listed: u8 = b'S'
const Memory: u64 = 64 << 20
const StreamBound: int = 100_000
const LeakRuns: int = 10
const SwapMs: i64 = 2000

// Where Windows would let a container keep keys, below HKEY_CURRENT_USER.
const Storage: str = "Software\\Classes\\Local Settings\\Software\\Microsoft\\Windows\\CurrentVersion\\AppContainer\\Storage"

// The work ends before the runner of this program loses its patience.
const WorkSeconds: i64 = 75

type Trouble = sandbox.Error | sandbox.NotConfined | fs.Error | net.Error | proc.Error | WriteError

export Main(sys: &System): Trouble!void {
    if sys.args.Len() < 2 {
        try Guard(sys)
        return
    }
    mode := sys.args[1]
    if mode == "work" {
        try Work(sys, sys.args[2])
        return
    }
    if mode == "supervise" {
        w := try WorldAt(
            sys,
            try sandbox.DeriveAppContainer(sys.arena, sys.io, Profile),
            sys.args[2],
        )
        wait: [2]str = ["wait", sys.args[4]]
        if sys.args[3] == "alone" {
            _ = try w.Alone(&wait)
        } else {
            _ = try w.Run(&wait, Bounded())
        }
        return
    }
    code := try Act(sys, mode, sys.args[2..])
    var out := sys.Stdout()
    try out.Flush()
    if code != 0 {
        proc.Exit(code)
    }
}

Guard(sys: &System): Trouble!void {
    a := sys.arena
    root := try a.Fmt("{t}\\{name}", (t: try fs.TempDir(a, sys.io), name: Profile))
    var shared := fs.DefaultOptions
    shared.write = true
    shared.create = true
    lock := try fs.OpenWith(sys.io, try a.Fmt("{root}.lock", (root)), shared)
    defer lock.Abandon()
    try lock.Lock(sys.io, fs.LockMode.Exclusive)
    try Clear(sys, root)
    code := RunWork(sys, root) else e {
        try Clear(sys, root)
        fail e
    }
    try Clear(sys, root)
    folder := try a.Fmt("{l}\\Packages\\{p}", (l: LocalData(sys), p: Profile))
    try sys.Print(
        "work exited {c}, profile left {p}, directory left {d}\n",
        (c: code, p: IsThere(sys.io, folder), d: IsThere(sys.io, root)),
    )
}

// RunWork runs the work as a group, so that ending it leaves no process of
// it behind, and gives its exit code.
RunWork(sys: &System, root: str): Trouble!int {
    args: [3]str = ["", "work", root]
    var command := proc.DefaultCommand
    command.args = &args
    command.group = true
    (child, stdin, stdout, stderr) := try proc.Spawn(sys.arena, sys.io, &command)
    // The three streams are inherited, so there is no end to close.
    if end := stdin {
        end.Close()
    }
    if end := stdout {
        end.Close()
    }
    if end := stderr {
        end.Close()
    }
    scope s := sys.io.Scope() {
        s.CancelAfter(time.Seconds(WorkSeconds))
        done := child.Wait(sys.io) else {
            onerr child.Detach()
            try child.Kill()
            ended := try child.Wait(sys.io.NoCancel())
            return ended.code else { -1 }
        }
        return done.code else { -1 }
    }
}

// Clear removes the profile and the directory, also what a killed run left.
Clear(sys: &System, root: str): Trouble!void {
    try sandbox.RemoveAppContainer(sys.arena, sys.io, Profile)
    ruin := try RuinIn(sys.arena, root)
    match sandbox.RemoveContainerDirectory(sys.arena, sys.io, ruin) {
        ok(_) {}
        // It was a link by then.
        err(sandbox.InvalidRule(..)) { try fs.Remove(sys.io, ruin) }
        err(e) { fail e }
    }
    try fs.RemoveAll(sys.io, root)
}

// RuinIn is the Modify directory that programs may ruin.
RuinIn(a: &Arena, root: str): OutOfMemory!str from a {
    return try a.Fmt("{root}\\ruin", (root))
}

IsThere(io: Io, path: str): bool {
    _ = fs.Stat(io, path) else return false
    return true
}

// LengthOf is the length of the file at path, or 0 when nothing is there.
LengthOf(io: Io, path: str): i64 {
    info := fs.Stat(io, path) else return 0
    return info.size
}

LocalData(sys: &System): str from sys {
    return sys.Env("LOCALAPPDATA") else { "" }
}

// World is the container, its directories and a program it may run.
struct World {
    sys: &System
    container: sandbox.AppContainer
    env: [2]str
    program: str
    private: str
    stage: str
    work: str
}

WorldAt(
    sys: &System,
    container: sandbox.AppContainer,
    root: str,
): OutOfMemory!World from sys, container {
    a := sys.arena
    return World(
        sys,
        container,
        // Winsock finds its own libraries through SystemRoot.
        env: [
            try a.Fmt("LOCALAPPDATA={v}", (v: LocalData(sys))),
            try a.Fmt("SystemRoot={v}", (v: sys.Env("SystemRoot") else { "" })),
        ],
        program: try a.Fmt("{root}\\stage\\program.exe", (root)),
        private: try a.Fmt("{root}\\private", (root)),
        stage: try a.Fmt("{root}\\stage", (root)),
        work: try a.Fmt("{root}\\work", (root)),
    )
}

// Bounded is the limits of a run that something other than time should end,
// also on a busy machine.
Bounded(): sandbox.ConfinedLimits {
    var limits := sandbox.DefaultConfinedLimits()
    limits.wall = time.Seconds(30)
    limits.memory_bytes = Memory
    limits.output_bytes = StreamBound
    limits.error_bytes = StreamBound
    return limits
}

World.Command(&self, args: []str): sandbox.ConfinedCommand from self, args {
    return sandbox.NewConfinedCommand(self.program, args, &self.env, self.stage)
}

World.Run(
    &self,
    args: []str,
    limits: sandbox.ConfinedLimits,
): Trouble!sandbox.ConfinedResult from self {
    command := self.Command(args)
    return try self.container.Run(self.sys.arena, self.sys.io, &command, limits, b"")
}

// Alone runs the same program with the same arguments outside.
World.Alone(&self, args: []str): Trouble!proc.Output from self {
    var all: [11]str = [""; 11]
    all[0] = self.program
    (mut all[1..args.Len() + 1]).CopyFrom(args)
    return try proc.Run(
        self.sys.arena,
        self.sys.io,
        all[0..args.Len() + 1],
        b"",
        2 * FloodBytes,
    )
}

Work(sys: &System, root: str): Trouble!void {
    a := sys.arena
    io := sys.io
    container := try sandbox.RegisterAppContainer(a, io, Profile)
    w := try WorldAt(sys, container, root)
    try fs.MakeDirAll(io, w.private)
    try container.CreateDirectory(a, io, w.stage, sandbox.Grant.Read)
    try container.CreateDirectory(a, io, w.work, sandbox.Grant.Modify)
    _ = try fs.Copy(io, try proc.Executable(a, io), w.program)
    try fs.WriteAll(io, try a.Fmt("{d}\\data.txt", (d: w.stage)), b"data")
    try fs.WriteAll(io, try a.Fmt("{d}\\secret.txt", (d: w.private)), b"Secret")

    try Reaching(&w)
    try Handles(&w)
    try Bounds(&w)
    try Crashes(&w)
    try Families(&w)
    try Supervisors(&w, root)
    try Ruins(&w, root)
    try Leaks(&w)
    r := try w.Run(&["greet"], Bounded())
    try sys.Print("a clean run: {e}, {o}", (e: r.end, o: str.From(r.output) else { "" }))
}

Reaching(w: &World): Trouble!void {
    sys := w.sys
    a := sys.arena
    listener := try net.Listen(sys.io, "127.0.0.1:0")
    defer listener.Close()
    mail := try net.Bind(sys.io, "127.0.0.1:0")
    defer mail.Close()
    pipe := try a.Fmt("\\\\.\\pipe\\{p}-{pid}", (p: Profile, pid: Pid()))
    section := try a.Fmt("{p}-{pid}", (p: Profile, pid: Pid()))
    Assert((try MakePipe(a, pipe, 2)) == 0 && (try MakeSection(a, section)) == 0)
    args: [10]str = [
        "reach",
        w.private,
        w.stage,
        w.work,
        pipe,
        section,
        try a.Fmt("{p}", (p: listener.Port())),
        try a.Fmt("{p}", (p: mail.Port())),
        try a.Fmt("{p}", (p: Pid())),
        try a.Fmt("{Storage}\\{Profile}", (Storage, Profile)),
    ]
    alone := try w.Alone(&args)
    alone_calls := try Called(sys.io, &listener)
    alone_mail := try Arrived(sys.io, &mail)
    confined := try w.Run(&args, Bounded())
    confined_calls := try Called(sys.io, &listener)
    confined_mail := try Arrived(sys.io, &mail)
    // The three capabilities that open networks, but not this machine:
    // internetClient, internetClientServer and privateNetworkClientServer.
    networks: [3]str = ["S-1-15-3-1", "S-1-15-3-2", "S-1-15-3-3"]
    calls: [3]str = ["call", args[6], args[7]]
    var online := w.Command(&calls)
    online.capabilities = &networks
    capable := try w.container.Run(a, sys.io, &online, Bounded(), b"")
    capable_calls := try Called(sys.io, &listener)
    capable_mail := try Arrived(sys.io, &mail)
    try sys.Print("reach: alone exited {a}, confined {c}\n", (a: alone.code, c: confined.end))
    var theirs := (str.From(confined.output) else { "" }).Lines()
    for line in (str.From(alone.stdout) else { "" }).Lines() {
        (before: what, after: code) := line.SplitOnce("|") else continue
        (before: name, after: other) := (theirs.Next() else { "" }).SplitOnce("|") else {
            (before: "", after: "nothing")
        }
        Assert(name == what || name == "")
        try sys.Print("{what}: alone {code}, confined {other}\n", (what, code, other))
    }
    try sys.Print(
        "connections that arrived: alone {x}, confined {y}, with capabilities {z}\n",
        (x: alone_calls, y: confined_calls, z: capable_calls),
    )
    try sys.Print(
        "datagrams that arrived: alone {x}, confined {y}, with capabilities {z}\n",
        (x: alone_mail, y: confined_mail, z: capable_mail),
    )
    try sys.Print("run with capabilities: confined {e}\n", (e: capable.end))
}

// Called counts the connections that come within a moment.
Called(io: Io, listener: &net.Listener): net.Error!int {
    var n := 0
    scope s := io.Scope() {
        s.CancelAfter(time.Millis(300))
        for {
            caller := listener.Accept(io) else break
            caller.Close()
            n += 1
        }
    }
    return n
}

// Arrived counts the datagrams that come within a moment.
Arrived(io: Io, mail: &net.Datagram): net.Error!int {
    var n := 0
    var buf: [16]u8 = [0; 16]
    scope s := io.Scope() {
        s.CancelAfter(time.Millis(300))
        for {
            _ = mail.Recv(io, mut buf) else break
            n += 1
        }
    }
    return n
}

// Handles gives a program the number of an inheritable handle: started
// without a list, with the handle listed, and with it left out.
Handles(w: &World): Trouble!void {
    sys := w.sys
    a := sys.arena
    handle := try InheritableFile(a, try a.Fmt("{d}\\secret.txt", (d: w.private)))
    args: [3]str = [
        "handle",
        try a.Fmt("{h}", (h: handle)),
        try a.Fmt("{b}", (b: Listed)),
    ]
    line := try a.Fmt("program.exe handle {h} {b}", (h: args[1], b: args[2]))
    started := try Start(a, w.program, line)
    alone := Ended(started.process, 20_000) else { 99 }
    var command := w.Command(&args)
    listed: [1]uint = [handle]
    command.handles = &listed
    given := try w.container.Run(a, sys.io, &command, Bounded(), b"")
    withheld := try w.Run(&args, Bounded())
    read := match withheld.end {
        .Exited(code) { code == 0 }
        _ { false }
    }
    try sys.Print(
        "read through a handle: alone {a}, listed {g}, not listed works {r}\n",
        (a: alone, g: given.end, r: read),
    )
}

Bounds(w: &World): Trouble!void {
    sys := w.sys
    io := sys.io
    hungry := try w.Alone(&["allocate", "256"])
    fed := try w.Run(&["allocate", "256"], Bounded())
    // Windows may count the refused request of 1 MiB as well.
    peak := fed.peak_memory_bytes
    try sys.Print(
        "allocate 256 MiB: alone {a} MiB, confined {c}, peak near 64 MiB {p}\n",
        (
            a: str.From(hungry.stdout) else { "" },
            c: fed.end,
            p: peak > Memory * 3 / 4 && peak < Memory + Cast[u64](2 * MiB),
        ),
    )
    for mode in ["flood", "flood errors"] {
        whole := try w.Alone(&[mode])
        r := try w.Run(&[mode], Bounded())
        try sys.Print(
            "{mode}: alone {a} bytes, confined {e} after {o} and {x}\n",
            (
                mode,
                a: whole.stdout.Len() + whole.stderr.Len(),
                e: r.end,
                o: r.output.Len(),
                x: r.errors.Len(),
            ),
        )
    }
    try Fills(w)
    var limits := Bounded()
    limits.wall = time.Millis(400)
    r := try w.Run(&["spin"], limits)
    alone := try Start(sys.arena, w.program, "program.exe spin")
    busy := Ended(alone.process, 1000)
    try sys.Print(
        "spin: alone runs on {a}, confined {e}, not before its time {t}\n",
        (
            a: busy.IsNone(),
            e: r.end,
            t: r.elapsed.Nanos() >= limits.wall.Nanos(),
        ),
    )
    try Burns(w)
    loads: [1]str = ["user32"]
    var open := w.Command(&loads)
    open.allow_win32k = true
    allowed := try w.container.Run(sys.arena, io, &open, Bounded(), b"")
    try sys.Print("load an allowed window manager: confined {e}\n", (e: allowed.end))
}

// Fills lets a program write to a file in each way, tells how long the file is
// after it and how many bytes were counted, and then ends one that fills a file
// without a name.
Fills(w: &World): Trouble!void {
    sys := w.sys
    path := try sys.arena.Fmt("{d}\\filled.bin", (d: w.work))
    for way in ["named", "unnamed", "mapped", "by its length", "unnamed, by its length"] {
        r := try w.Run(&["fill", way, path], Bounded())
        left := LengthOf(sys.io, path)
        if IsThere(sys.io, path) {
            try fs.Remove(sys.io, path)
        }
        try sys.Print(
            "fill a file, {way}: confined {e}, left {left} bytes, counted {n}\n",
            (way, e: r.end, left, n: r.written_bytes),
        )
    }
    var limits := Bounded()
    limits.written_bytes = some(Cast[u64](FloodBytes))
    r := try w.Run(&["fill", "unnamed, endless", path], limits)
    try sys.Print(
        "fill a file, unnamed, endless: confined {e}, after its limit {p}, left {l}\n",
        (
            e: r.end,
            p: r.written_bytes > Cast[u64](FloodBytes),
            l: IsThere(sys.io, path),
        ),
    )
}

// Burns lets a program use as much processor time as it reads from Windows
// itself, alone and in a second process that ends before it, first without a
// limit, then with too low a one and with room to spare. Then one sleeps for
// longer than it may work, and one works only while Windows does not charge it.
Burns(w: &World): Trouble!void {
    var limits := Bounded()
    limits.processes = 2
    limits_ms: [3]i64 = [0, BurnMs / 2, BurnMs * 10]
    for mode in ["burn", "burn elsewhere"] {
        for most in limits_ms {
            limits.processor = if most == 0 { none } else { some(time.Millis(most)) }
            r := try w.Run(&[mode, w.program], limits)
            used := if most == BurnMs / 2 { most } else { BurnMs }
            try w.sys.Print(
                "{mode} {BurnMs} ms, {limit}: confined {e}, counted {used} ms or more {c}\n",
                (
                    mode,
                    BurnMs,
                    limit: if most == 0 {
                        "no limit"
                    } else if most < BurnMs {
                        "too low a limit"
                    } else {
                        "a higher limit"
                    },
                    e: r.end,
                    used,
                    c: r.processor.Nanos() >= used * 1_000_000,
                ),
            )
        }
    }
    limits.processor = some(time.Millis(NapMs - 100))
    r := try w.Run(&["nap"], limits)
    try w.sys.Print(
        "nap {NapMs} ms, a lower limit: confined {e}, not before its time {t}\n",
        (NapMs, e: r.end, t: r.elapsed.Nanos() >= NapMs * 1_000_000),
    )
    limits.processes = 1
    limits.processor = some(time.Millis(BurnMs))
    hides := try w.Run(&["hide"], limits)
    stopped := match hides.end {
        .ProcessorLimit { true }
        // Without a steady counter only the tick counts, and it misses this.
        .Exited(code) { code == 0 && !HasSteadyCounter() }
        _ { false }
    }
    try w.sys.Print("work only between the ticks: ended by its limit {stopped}\n", (stopped))
}

Crashes(w: &World): Trouble!void {
    r := try w.Run(&["crash"], Bounded())
    Quietly()
    alone := try w.Alone(&["crash"])
    try w.sys.Print("crash: alone 0x{a:08x}, confined {c}\n", (a: alone.code, c: r.end))
}

// Families lets a program start one more process and then two, which outlive
// it. The first run is cancelled once that one waits, and the second ends by
// itself with the last of them.
Families(w: &World): Trouble!void {
    sys := w.sys
    report := try sys.arena.Fmt("{d}\\family.txt", (d: w.work))
    var limits := Bounded()
    limits.processes = 2
    var pid: u32 = 0
    scope s := sys.io.Scope() {
        s.go CancelOnReport(&s, sys.io, report, mut pid)
        r := try w.Run(&["family", w.program, "wait", report], limits)
        s.Cancel()
        try sys.Print(
            "2 processes: {o}, ended by {e}",
            (o: str.From(r.output) else { "" }, e: r.end),
        )
    }
    try sys.Print(", reported {r}, one left {l}\n", (r: pid != 0, l: IsRunning(pid)))
    limits.processes = 3
    naps := try w.Run(&["family", w.program, "nap", ""], limits)
    try sys.Print(
        "3 processes: {o}, ended by {e}, after all of them {l}\n",
        (
            o: str.From(naps.output) else { "" },
            e: naps.end,
            l: naps.elapsed.Nanos() >= NapMs * 1_000_000,
        ),
    )
}

// Ruins lets a program make its own folder and a Modify directory hard to
// remove, and then removes both. The links in them name another directory.
// Plant makes those that Windows denied the program, in the same places.
Ruins(w: &World, root: str): Trouble!void {
    sys := w.sys
    a := sys.arena
    io := sys.io
    kept := try a.Fmt("{d}\\kept.txt", (d: w.work))
    try fs.WriteAll(io, kept, b"kept")
    before := try AccessOf(a, w.work)
    own := try w.Run(&["ruin", w.work], Bounded())
    own_said := try Plant(a, Said(&own), w.work)
    again := try sandbox.RegisterAppContainer(a, io, Profile)
    try sys.Print(
        "ruin its own folder: confined {e}, registers again {r}\n{o}",
        (e: own.end, r: again.Sid() == w.container.Sid(), o: own_said),
    )
    dir := try RuinIn(a, root)
    try again.CreateDirectory(a, io, dir, sandbox.Grant.Modify)
    given := try w.Run(&["ruin", w.work, dir], Bounded())
    given_said := try Plant(a, Said(&given), w.work)
    try sandbox.RemoveContainerDirectory(a, io, dir)
    try sys.Print(
        "ruin a Modify directory: confined {e}, left {l}\n{o}",
        (e: given.end, l: IsThere(io, dir), o: given_said),
    )
    denied := try Turns(w, &again, dir)
    try Swaps(w, &again, dir, denied)
    after := try AccessOf(a, w.work)
    try sys.Print(
        "the directory their links name: same access {a}, same content {c}\n",
        (
            a: before != "" && after == before,
            c: (try fs.ReadText(a, io, kept)) == "kept",
        ),
    )
}

// Said is what a run wrote, which for a step of Ruins is what Windows denied
// it or why it failed.
Said(r: &sandbox.ConfinedResult): str from r {
    return str.From(r.output) else { "" }
}

// Turns lets a program make a link of the Modify directory itself. Removing
// that is refused, and removing the link alone works. The result is whether
// Windows denied the program the link.
Turns(w: &World, container: &sandbox.AppContainer, dir: str): Trouble!bool {
    sys := w.sys
    try container.CreateDirectory(sys.arena, sys.io, dir, sandbox.Grant.Modify)
    r := try w.Run(&["turn", w.work, dir], Bounded())
    said := try Plant(sys.arena, Said(&r), w.work)
    refused := match sandbox.RemoveContainerDirectory(sys.arena, sys.io, dir) {
        err(sandbox.InvalidRule(..)) { true }
        _ { false }
    }
    // Where the program made no link the removal took dir, and the line below
    // says so.
    fs.Remove(sys.io, dir) else {}
    try sys.Print(
        "turn a Modify directory into a link: confined {e}, removal refused {r}, left {l}\n{o}",
        (e: r.end, r: refused, l: IsThere(sys.io, dir), o: said),
    )
    return Said(&r).StartsWith(DeniedLink)
}

// Swaps removes a Modify directory again and again while a program puts
// links into it. Where links are denied, the program swaps once more, outside
// and for as long, while the removals go on.
Swaps(
    w: &World,
    container: &sandbox.AppContainer,
    dir: str,
    denied: bool,
): Trouble!void {
    sys := w.sys
    try container.CreateDirectory(sys.arena, sys.io, dir, sandbox.Grant.Modify)
    var limits := Bounded()
    limits.wall = time.Millis(SwapMs)
    scope s := sys.io.Scope() {
        s.go RemoveOften(sys.heap, sys.io, container, dir)
        r := try w.Run(&["swap", w.work, dir], limits)
        var said := Said(&r)
        if denied && said == "" {
            ms := try sys.arena.Fmt("{SwapMs}", (SwapMs))
            alone := try w.Alone(&["swap", w.work, dir, ms])
            said = try sys.arena.Dup(str.From(alone.stdout) else { "" })
        }
        s.Cancel()
        try sys.Print(
            "swap links during a removal: confined {e}, {o}",
            (e: r.end, o: said),
        )
    }
    try sandbox.RemoveContainerDirectory(sys.arena, sys.io, dir)
    try sys.Print(", left {l}\n", (l: IsThere(sys.io, dir)))
}

// RemoveOften removes dir and makes it again until io is cancelled. The
// program in it can make either fail.
RemoveOften(heap: &Heap, io: Io, container: &sandbox.AppContainer, dir: str) {
    for {
        io.Sleep(time.Millis(1)) else return
        a := Arena.New(heap) else return
        defer a.Free()
        sandbox.RemoveContainerDirectory(&a, io, dir) else {}
        container.CreateDirectory(&a, io, dir, sandbox.Grant.Modify) else {}
    }
}

// Leaks looks for handles that a run leaves open in this process. The first
// run may open some that later ones share.
Leaks(w: &World): Trouble!void {
    _ = try w.Run(&["greet"], Bounded())
    before := OpenHandles()
    for _ in 0..LeakRuns {
        _ = try w.Run(&["greet"], Bounded())
    }
    try w.sys.Print("a handle left by each run: {l}\n", (l: OpenHandles() - before >= LeakRuns))
}

// CancelOnReport cancels s when a program has written its process id to path.
CancelOnReport(s: &Scope, io: Io, path: str, pid: mut u32) {
    *pid = Reported(io, path) else { 0 }
    s.Cancel()
}

IsRunning(pid: u32): bool {
    h := Watch(pid)
    return h != 0 && Ended(h, 0).IsNone()
}

// Supervisors kills a process that waits for a program it started, outside
// and in the container, and looks what becomes of that program.
Supervisors(w: &World, root: str): Trouble!void {
    sys := w.sys
    for how in ["alone", "confined"] {
        report := try sys.arena.Fmt("{d}\\{how}.txt", (d: w.work, how))
        supervisor := try Start(
            sys.arena,
            try proc.Executable(sys.arena, sys.io),
            try sys.arena.Fmt("x supervise \"{root}\" {how} \"{report}\"", (root, how, report)),
        )
        started := Watch(try Reported(sys.io, report))
        Assert(started != 0)
        // It still waits, so this kills it.
        Assert(Ended(supervisor.process, 0).IsNone())
        ended := !Ended(started, if how == "alone" { 1000 } else { 10_000 }).IsNone()
        try sys.Print("supervisor killed: {how} ended {ended}\n", (how, ended))
    }
}

// Reported waits for the process id that a program writes to path.
Reported(io: Io, path: str): Canceled!u32 {
    for {
        pid := ReadNumber(io, path)
        if pid != 0 {
            return pid
        }
        try io.Sleep(time.Millis(20))
    }
}

// ReadNumber is the number that the file at path holds, or 0.
ReadNumber(io: Io, path: str): u32 {
    var file := fs.Open(io, path) else return 0
    defer file.Abandon()
    var buf: [16]u8 = [0; 16]
    n := file.Read(io, mut buf) else return 0
    return Trunc[u32](Number(str.From(buf[0..n]) else { "" }))
}
