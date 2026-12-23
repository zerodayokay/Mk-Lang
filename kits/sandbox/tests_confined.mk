// Why: a wrong quote or an accepted bad bound changes what an untrusted
// program is told or may use, and a missed mismatch lets it run unconfined.
// What: the command line, refusals, job settings, access lists and the
// comparison of a child with its request, on every target.
// How: expected text is written out by hand. Each refusal changes one field
// of a command that is accepted, and each mismatch one field of a record
// that matches.

import src.confine.record
import std.time

const TestEnv: []str = ["LOCALAPPDATA=C:\\data"]

TestCommand(args: []str): ConfinedCommand from args {
    return NewConfinedCommand("C:\\stage\\tool.exe", args, TestEnv, "C:\\stage")
}

test "Sandbox confined command lines quote each argument for the C runtime" (sys: &System) {
    a := sys.arena
    args := ["plain", "", "a b", "say \"hi\"", "dir\\", "a\\\\b", "x\\\"y", "tab\there"]
    quoted := [
        "\"plain\"",
        "\"\"",
        "\"a b\"",
        "\"say \\\"hi\\\"\"",
        "\"dir\\\\\"",
        "\"a\\\\b\"",
        "\"x\\\\\\\"y\"",
        "\"tab\there\"",
    ]
    var want := Text.New(a)
    try want.Push("\"C:\\stage\\tool.exe\"")
    for one in quoted {
        try want.Push(" ")
        try want.Push(one)
    }
    p := try WindowsX64.PreviewConfined(a, &TestCommand(&args), DefaultConfinedLimits())
    Assert(p.command_line == want.Str())
}

test "Sandbox confined previews turn bounds into job limits and policies" (sys: &System) {
    a := sys.arena
    var limits := DefaultConfinedLimits()
    limits.memory_bytes = 10 * 4096 + 5
    one := try WindowsX64.PreviewConfined(a, &TestCommand(NoText), limits)
    Assert(one.job.active_process_limit == 1 && one.job.job_mem_bytes == 40960)
    Assert(one.job.kill_on_job_close && one.job.die_on_unhandled_exception)
    Assert(one.job.ui_restrict_flags == JobUiLimitAll)
    Assert(one.denies_children && one.denies_win32k)
    var command := TestCommand(NoText)
    command.allow_win32k = true
    limits.processes = 3
    three := try WindowsX64.PreviewConfined(a, &command, limits)
    Assert(three.job.active_process_limit == 3)
    Assert(!three.denies_children && !three.denies_win32k)
}

// Refused is whether the preview refuses the pair as an invalid rule.
Refused(a: &Arena, command: &ConfinedCommand, limits: ConfinedLimits): bool {
    return match WindowsX64.PreviewConfined(a, command, limits) {
        ok(_) { false }
        err(e) { IsInvalidRuleErr(e) }
    }
}

test "Sandbox confined previews refuse paths and programs that would be read differently" (sys: &System) {
    a := sys.arena
    limits := DefaultConfinedLimits()
    Assert(!Refused(a, &TestCommand(NoText), limits))
    for exe in ["", "tool.exe", "C:tool.exe", "\\tool.exe", "C:\\stage\\tool.bat", "C:\\stage\\tool.cmd",
        "C:\\stage\\tool", "C:\\a\"b.exe", "C:\\stage\\a\0.exe"] {
        var command := TestCommand(NoText)
        command.exe = exe
        Assert(Refused(a, &command, limits))
    }
    for exe in ["c:/stage/TOOL.EXE", "\\\\?\\C:\\stage\\tool.exe"] {
        var command := TestCommand(NoText)
        command.exe = exe
        Assert(!Refused(a, &command, limits))
    }
    for dir in ["", "stage", "C:\\st\0age"] {
        var command := TestCommand(NoText)
        command.dir = dir
        Assert(Refused(a, &command, limits))
    }
    // No other target has a run, so none can take a bound and not keep it.
    var budgeted := limits
    budgeted.processor = some(time.Seconds(1))
    for given in [limits, budgeted] {
        for target in [LinuxX64, LinuxArm, MacArm] {
            match target.PreviewConfined(a, &TestCommand(NoText), given) {
                ok(_) { Assert(false) }
                err(e) { Assert(IsUnsupportedTargetErr(e)) }
            }
        }
    }
}

test "Sandbox confined previews refuse malformed text, handles and capabilities" (sys: &System) {
    a := sys.arena
    limits := DefaultConfinedLimits()
    nul: [1]str = ["a\0b"]
    Assert(Refused(a, &TestCommand(&nul), limits))
    envs: [6][2]str = [
        ["LOCALAPPDATA=C:\\d", "NOVALUE"],
        ["LOCALAPPDATA=C:\\d", "=C:=C:\\x"],
        ["LOCALAPPDATA=C:\\d", "A=x\0y"],
        ["LOCALAPPDATA=C:\\d", "localappdata=C:\\e"],
        ["PATH=C:\\x", "LOCALAPPDATA2=C:\\d"],
        ["LOCALAPPDATA=C:\\d", ""],
    ]
    for i in 0..envs.Len() {
        Assert(Refused(a, &NewConfinedCommand("C:\\t.exe", NoText, &envs[i], "C:\\"), limits))
    }
    empty: [2]str = ["localAppData=", "A==b"]
    Assert(!Refused(a, &NewConfinedCommand("C:\\t.exe", NoText, &empty, "C:\\"), limits))
    var command := TestCommand(NoText)
    twice: [3]uint = [4, 8, 4]
    command.handles = &twice
    Assert(Refused(a, &command, limits))
    command.handles = twice[0..2]
    Assert(!Refused(a, &command, limits))
    many := try a.Slice[uint](65)
    for i in 0..many.Len() {
        many[i] = Cast[uint](4 * i + 4)
    }
    command.handles = many[..]
    Assert(Refused(a, &command, limits))
    command.handles = many[0..64]
    Assert(!Refused(a, &command, limits))
    // The container's own SID and a user's are no capability.
    for sid in ["S-1-15-2-1", "S-1-5-32-544", "", "S-1-15-3-1\0"] {
        one: [1]str = [sid]
        var asks := TestCommand(NoText)
        asks.capabilities = &one
        Assert(Refused(a, &asks, limits))
    }
}

test "Sandbox confined previews refuse a command line one unit too long" (sys: &System) {
    a := sys.arena
    limits := DefaultConfinedLimits()
    // "C:\stage\tool.exe" in quotes, a space and two quotes take 22 units,
    // and each face takes two.
    var text := Text.New(a)
    try text.Push("x")
    for _ in 0..(32766 - 23) / 2 {
        try text.Push("\u{1F600}")
    }
    try text.Push("y")
    long: [1]str = [try a.Dup(text.Str())]
    p := try WindowsX64.PreviewConfined(a, &TestCommand(&long), limits)
    Assert(Utf16Units(p.command_line) == 32766)
    try text.Push("z")
    longer: [1]str = [text.Str()]
    Assert(Refused(a, &TestCommand(&longer), limits))
}

test "Sandbox confined limits are checked at both ends of each range" (sys: &System) {
    a := sys.arena
    command := TestCommand(NoText)
    top := MaxStreamBytes
    for bytes in [0, top] {
        var limits := DefaultConfinedLimits()
        limits.input_bytes = bytes
        limits.output_bytes = bytes
        limits.error_bytes = bytes
        limits.memory_bytes = 4096
        limits.wall = time.Nanos(1)
        Assert(!Refused(a, &command, limits))
        ends: [2]i64 = [1, 0x7FFF_FFFF_FFFF_FFFF]
        for nanos in ends {
            limits.processor = some(time.Nanos(nanos))
            Assert(!Refused(a, &command, limits))
        }
    }
    for i in 0..11 {
        var limits := DefaultConfinedLimits()
        if i == 0 { limits.input_bytes = -1 }
        if i == 1 { limits.input_bytes = top + 1 }
        if i == 2 { limits.output_bytes = -1 }
        if i == 3 { limits.output_bytes = top + 1 }
        if i == 4 { limits.error_bytes = -1 }
        if i == 5 { limits.error_bytes = top + 1 }
        if i == 6 { limits.wall = time.Nanos(0) }
        if i == 7 { limits.memory_bytes = 4095 }
        if i == 8 { limits.processes = 0 }
        // A run that is charged nothing would pass a limit of nothing.
        if i == 9 { limits.processor = some(time.Nanos(0)) }
        if i == 10 { limits.processor = some(time.Nanos(-1)) }
        Assert(Refused(a, &command, limits))
    }
}

test "Sandbox container names cannot reach another folder or an installed package" (sys: &System) {
    for name in [
        "a",
        "Contoso.Tool-1 x",
        "0",
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    ] {
        Assert(NameAccepted(name))
    }
    for name in ["", ".", "..", "a.", ".a", " a", "a ", "a\\b", "a/b", "a:b", "tool_8wekyb3d8bbwe", "a\0",
        "é", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"] {
        Assert(!NameAccepted(name))
    }
}

NameAccepted(name: str): bool {
    CheckContainerName(name) else return false
    return true
}

test "Sandbox directory access lists name the user, the system and one container" (sys: &System) {
    a := sys.arena
    read := try record.GrantSddl(a, "S-1-5-21-7", "S-1-15-2-9", false)
    Assert(read == "O:S-1-5-21-7D:P(A;OICI;FA;;;S-1-5-21-7)(A;OICI;FA;;;SY)(A;OICI;0x1200a9;;;S-1-15-2-9)")
    modify := try record.GrantSddl(a, "S-1-5-21-7", "S-1-15-2-9", true)
    Assert(modify.StartsWith("O:S-1-5-21-7D:P(A;OICI;FA;;;S-1-5-21-7)(A;OICI;FA;;;SY)"))
    Assert(modify.EndsWith("(A;;0x1201bf;;;S-1-15-2-9)(A;OICIIO;0x1301bf;;;S-1-15-2-9)"))
    Assert(modify.Len() == 113)
}

test "Sandbox directory paths are taken only below a drive and as written" (sys: &System) {
    a := sys.arena
    for path in ["C:\\a\\b", "C:/a/b", "C:\\\\a//b\\", "C:\\a\\b/"] {
        place := PlaceOf(a, path).Must()
        Assert(place.drive == "C:\\" && place.below == "a\\b")
    }
    Assert(PlaceOf(a, "d:\\.a b\\..c").Must().below == ".a b\\..c")
    for path in [
        "",
        "a",
        "a\\b",
        "\\a",
        "C:",
        "C:a",
        ":\\a",
        "1:\\a",
        "C:\\",
        "c:/",
        "C:\\\\",
        "C:/\\/",
        "\\\\server\\share",
        "\\\\server\\share\\",
        "\\\\server\\share\\a",
        "//server/share/a",
        "\\\\?\\C:\\",
        "\\\\?\\C:\\a",
        "\\\\.\\C:\\a",
        "\\??\\C:\\a",
        "C:\\.",
        "C:\\..",
        "C:\\a\\..",
        "C:\\a\\.\\b",
        "C:\\a\\..\\b",
        "C:/a/../b",
        "C:\\a\\b.",
        "C:\\a \\b",
        "C:\\a...\\b",
        "C:\\a:b",
        "C:\\a::$INDEX_ALLOCATION",
        "C:\\a\0b",
    ] {
        Assert(IsRefused(a, path))
    }
    long := a.Slice[u8](MaxPathBytes).Must()
    for i in 0..long.Len() {
        long[i] = b'a'
    }
    Assert(IsRefused(a, a.Fmt("C:\\{l}", (l: str.From(long[..]).Must())).Must()))
}

IsRefused(a: &Arena, path: str): bool {
    _ = PlaceOf(a, path) else e {
        return match e {
            InvalidRule(..) { true }
            OutOfMemory { false }
        }
    }
    return false
}

// Mismatch is the rule CheckConfined reports, or "" when all of them hold.
Mismatch(asked: &record.Request, seen: &record.Confinement): str {
    CheckConfined(asked, seen) else e return e.rule
    return ""
}

test "Sandbox compares every reported restriction with the request" {
    one: [1]str = ["S-1-15-3-1"]
    asked := record.Request(
        exe: "",
        command_line: "",
        environment: NoText,
        dir: "",
        container: "S-1-15-2-9",
        capabilities: &one,
        handles: NoHandles,
        job: 0,
        token: 0,
        deny_children: true,
        deny_win32k: true,
    )
    good := record.Confinement(
        container: some("S-1-15-2-9"),
        capabilities: 1,
        has_capabilities: true,
        integrity_rid: IntegrityLow,
        elevated: false,
        privileges: 1,
        in_job: true,
        ui_flags: JobUiLimitAll,
        denies_children: true,
        denies_win32k: true,
    )
    Assert(Mismatch(&asked, &good) == "")
    rules := ["container", "container", "capabilities", "capabilities", "integrity level",
        "administrator rights", "privileges", "job", "job", "child process policy", "win32k policy"]
    for i, rule in rules {
        var seen := good
        if i == 0 { seen.container = none }
        if i == 1 { seen.container = some("S-1-15-2-8") }
        if i == 2 { seen.capabilities = 2 }
        if i == 3 { seen.has_capabilities = false }
        if i == 4 { seen.integrity_rid = IntegrityMedium }
        if i == 5 { seen.elevated = true }
        if i == 6 { seen.privileges = 2 }
        if i == 7 { seen.in_job = false }
        if i == 8 { seen.ui_flags = JobUiLimitAll ^ JobUiLimitDesktop }
        if i == 9 { seen.denies_children = false }
        if i == 10 { seen.denies_win32k = false }
        Assert(Mismatch(&asked, &seen) == rule)
    }
    // A policy that was not asked for is not required.
    var open := asked
    open.deny_children = false
    open.deny_win32k = false
    var lax := good
    lax.denies_children = false
    lax.denies_win32k = false
    Assert(Mismatch(&open, &lax) == "")
}

test "Sandbox compares the limits of the job with the request" {
    asked := WinJobLimits(
        active_process_limit: 1,
        job_mem_bytes: 4096,
        kill_on_job_close: true,
        die_on_unhandled_exception: true,
        ..zero
    )
    CheckJob(asked, asked) else { Assert(false) }
    for i, rule in ["process count", "memory limit", "job", "job"] {
        var seen := asked
        if i == 0 { seen.active_process_limit = 0 }
        if i == 1 { seen.job_mem_bytes = 0 }
        if i == 2 { seen.kill_on_job_close = false }
        if i == 3 { seen.die_on_unhandled_exception = false }
        var found := ""
        CheckJob(asked, seen) else e { found = e.rule }
        Assert(found == rule)
    }
}

test "Sandbox tells an exception code from an exit code" (sys: &System) {
    a := sys.arena
    codes: [8]u32 = [0, 101, 0x7FFFFFFF, 0x80000000, 0xC0000005, 0xEFFFFFFF, 0xF0000000, 0xFFFFFFFF]
    texts := ["exited 0", "exited 101", "exited 2147483647", "crashed 0x80000000", "crashed 0xc0000005",
        "crashed 0xefffffff", "exited 4026531840", "exited 4294967295"]
    for i, code in codes {
        Assert((try a.Fmt("{end}", (end: EndOf(record.Ending.Ended, code)))) == texts[i])
    }
    // A bound that ended the run explains it, whatever the code says.
    Assert((try a.Fmt("{end}", (end: EndOf(record.Ending.Memory, 0xC0000017)))) == "memory")
}
