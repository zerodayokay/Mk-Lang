// Why: an untrusted program may use only what its caller can name, count and
// check before anything starts.
//
// What: ConfinedCommand, ConfinedLimits, and Platform.PreviewConfined with
// the settings that it derives, the quoted command line among them.
//
// How: pure text and range checks, on every target. AppContainer.Run in
// confinement.mk starts from the same preview.

import std.ascii
import std.time

const NoText: []str = []
const NoHandles: []uint = []
const MaxStreamBytes: int = 1 << 30
const MaxCommandUnits: int = 32767
const MaxHandles: int = 64
const PageBytes: u64 = 4096

/// What to start in a container. The child gets nothing that is not named
/// here: no variable, no handle and no capability of this process.
export struct ConfinedCommand {
    /// The absolute path of the program, ending in .exe. Windows opens it
    /// with the rights of this process, so the container needs no access to
    /// it, but does to every library and file that the program opens itself.
    export exe: str
    /// The arguments after the program's own name.
    export args: []str
    /// The whole environment, as NAME=value. Windows needs LOCALAPPDATA in
    /// it and gives the child its own LOCALAPPDATA, TEMP and TMP in place of
    /// yours: the folder Packages\name\AC below that value, and its Temp.
    /// Those exist when the value is this user's own LOCALAPPDATA.
    export env: []str
    /// The absolute path of the working directory, which has to exist. The
    /// container needs access to it only to use relative paths.
    export dir: str
    /// Handles of this process that the child inherits under the same
    /// numbers, at most 64. Each must be open and inheritable. The caller
    /// keeps them.
    export handles: []uint
    /// Capability SIDs, such as "S-1-15-3-1" for outgoing internet
    /// connections. None of them opens this machine's loopback address.
    export capabilities: []str
    /// Leave the window manager's part of the kernel open. The program can
    /// then read everything on the user's screen and install a hook for the
    /// user's keys, so set this only for a program that you trust with both.
    /// Without it a program that links user32.dll, directly or not, ends with
    /// Crashed 0xC0000142.
    export allow_win32k: bool
}

/// A command with no extra handle, no capability and no window manager.
export NewConfinedCommand(
    exe: str,
    args: []str,
    env: []str,
    dir: str,
): ConfinedCommand from exe, args, env, dir {
    return ConfinedCommand(
        exe,
        args,
        env,
        dir,
        handles: NoHandles,
        capabilities: NoText,
        allow_win32k: false,
    )
}

/// The bounds of one run. Each one is enforced on its own.
export struct ConfinedLimits {
    /// The most input Run accepts, in bytes, 0 to 2^30.
    export input_bytes: int
    /// The most the child may write to standard output, in bytes, 0 to
    /// 2^30. One byte more ends it.
    export output_bytes: int
    /// The same bound for standard error, counted separately.
    export error_bytes: int
    /// The longest the run may take from the child's first instruction, in
    /// real time, not processor time. Above 0.
    export wall: time.Duration
    /// The most processor time the run may use, above 0, or none for no bound.
    /// It is counted as in ConfinedResult.processor, for all processes together,
    /// so waiting is free and four busy threads use it four times as fast. Run
    /// looks at the count every 10 to 16 milliseconds, later on a busy machine,
    /// and ends the run when it is higher. A program can hide work from it in a
    /// second process, and on a processor whose counter changes its rate. Only
    /// wall ends one that does, and one that waits.
    export processor: ?time.Duration
    /// The most memory all processes of the run may commit together, in
    /// bytes, counted in whole pages of 4096. At least one page. Asking for
    /// more ends the run. Only private memory counts: nothing but wall bounds
    /// shared memory without a file (CreateFileMapping on the paging file).
    export memory_bytes: u64
    /// The most bytes the run may write, or none for no bound. They are counted
    /// as in ConfinedResult.written_bytes, so both output streams count and a
    /// mapped file does not. Windows refuses no write for it: Run looks at the
    /// count every 10 to 16 milliseconds, later on a busy machine, and ends the
    /// run when it is higher. What the program writes between two looks gets
    /// past, and so does a single write of any size, which counts only once it
    /// has finished. This is no bound on the space that files take.
    export written_bytes: ?u64
    /// The most processes at once, the program itself included. With 1 the
    /// program cannot start another. Above 0.
    export processes: u32
}

/// Bounds for a short job of one process: 1 MiB in, 1 MiB out, 64 KiB of
/// errors, 5 seconds and 512 MiB. Processor time and written bytes have no
/// bound.
export DefaultConfinedLimits(): ConfinedLimits {
    return ConfinedLimits(
        input_bytes: 1 << 20,
        output_bytes: 1 << 20,
        error_bytes: 1 << 16,
        wall: time.Seconds(5),
        processor: none,
        memory_bytes: 512 << 20,
        written_bytes: none,
        processes: 1,
    )
}

/// What Run asks Windows for. The text borrows the preview arena.
export struct ConfinedPreview {
    /// The command line, quoted so that the child reads back each argument
    /// as it was given.
    export command_line: str
    /// The limits of the job, which also ends with this process.
    export job: WinJobLimits
    /// Whether Windows refuses the child a process of its own.
    export denies_children: bool
    /// Whether Windows refuses it the window manager.
    export denies_win32k: bool
}

/// Checks a command and its bounds, and returns the settings Run uses.
/// Opens nothing and looks at no path. InvalidRule for a bound outside its
/// range, a path that is not absolute or not an .exe, text with a NUL, a
/// malformed or repeated variable, an environment without LOCALAPPDATA, and
/// a command line over 32,766 UTF-16 units. A batch file is refused because
/// cmd.exe would read its arguments by other rules. O(text) time and space
/// in a, and O(n^2) in variables.
export Platform.PreviewConfined(
    self,
    a: &Arena,
    command: &ConfinedCommand,
    limits: ConfinedLimits,
): Error!ConfinedPreview from a {
    try self.Require(Facility.AppContainer)
    try CheckLimits(limits)
    try CheckCommand(command)
    return ConfinedPreview(
        command_line: try CommandLine(a, command),
        job: WinJobLimits(
            active_process_limit: limits.processes,
            job_mem_bytes: limits.memory_bytes / PageBytes * PageBytes,
            ui_restrict_flags: JobUiLimitAll,
            kill_on_job_close: true,
            die_on_unhandled_exception: true,
            ..zero
        ),
        denies_children: limits.processes == 1,
        denies_win32k: !command.allow_win32k,
    )
}

CheckLimits(limits: ConfinedLimits): InvalidRule!void {
    for bytes in [limits.input_bytes, limits.output_bytes, limits.error_bytes] {
        if bytes < 0 || bytes > MaxStreamBytes {
            fail InvalidRule(reason: "a stream bound must be 0 to 2^30 bytes")
        }
    }
    if limits.wall.Nanos() <= 0 {
        fail InvalidRule(reason: "wall must be above 0")
    }
    if most := limits.processor {
        if most.Nanos() <= 0 {
            fail InvalidRule(reason: "processor must be above 0")
        }
    }
    if limits.memory_bytes < PageBytes || limits.processes == 0 {
        fail InvalidRule(reason: "memory_bytes must be a page and processes above 0")
    }
}

CheckCommand(command: &ConfinedCommand): InvalidRule!void {
    if !IsAbsolute(command.exe) || !IsAbsolute(command.dir) {
        fail InvalidRule(reason: "exe and dir must be absolute Windows paths")
    }
    if command.exe.Has("\0") || command.exe.Has("\"") || command.dir.Has("\0") {
        fail InvalidRule(reason: "exe or dir holds a NUL or a quote")
    }
    n := command.exe.Len()
    if n < 4 || !ascii.EqualFold(command.exe.AsBytes()[n - 4..], ".exe".AsBytes()) {
        fail InvalidRule(reason: "exe must end in .exe")
    }
    for arg in command.args {
        if arg.Has("\0") {
            fail InvalidRule(reason: "an argument contains NUL")
        }
    }
    for sid in command.capabilities {
        if !sid.StartsWith("S-1-15-3-") || sid.Has("\0") {
            fail InvalidRule(reason: "a capability must be a SID that starts with S-1-15-3-")
        }
    }
    if command.handles.Len() > MaxHandles {
        fail InvalidRule(reason: "at most 64 handles")
    }
    for i, handle in command.handles {
        for other in command.handles[0..i] {
            if handle == other {
                fail InvalidRule(reason: "a handle is named twice")
            }
        }
    }
    try CheckEnvironment(command.env)
}

// IsAbsolute is whether path starts with a drive and a separator, or with
// two backslashes.
IsAbsolute(path: str): bool {
    return StartsWithDrive(path) || path.Len() > 2 && path.StartsWith("\\\\")
}

StartsWithDrive(path: str): bool {
    b := path.AsBytes()
    return b.Len() > 2 && ascii.IsAlpha(b[0]) && b[1] == b':' && (b[2] == b'\\' || b[2] == b'/')
}

CheckEnvironment(env: []str): InvalidRule!void {
    var has_base := false
    for i, entry in env {
        name := (try NameOf(entry)).AsBytes()
        has_base = has_base || ascii.EqualFold(name, "LOCALAPPDATA".AsBytes())
        for other in env[0..i] {
            if ascii.EqualFold(name, (try NameOf(other)).AsBytes()) {
                fail InvalidRule(reason: "an environment variable is set twice")
            }
        }
    }
    if !has_base {
        fail InvalidRule(reason: "the environment must set LOCALAPPDATA")
    }
}

NameOf(entry: str): InvalidRule!str from entry {
    if entry.Has("\0") {
        fail InvalidRule(reason: "an environment entry contains NUL")
    }
    (before, ..) := entry.SplitOnce("=") else {
        fail InvalidRule(reason: "an environment entry must be NAME=value")
    }
    if before.Len() == 0 {
        fail InvalidRule(reason: "an environment entry must be NAME=value")
    }
    return before
}

// CommandLine joins the program and its arguments as CommandLineToArgvW and
// the C runtime take them apart.
CommandLine(a: &Arena, command: &ConfinedCommand): InvalidRule|OutOfMemory!str from a {
    var line := Text.New(a)
    // The program's own name has a rule of its own: a quote ends it and a
    // backslash is never special.
    try line.Push("\"")
    try line.Push(command.exe)
    try line.Push("\"")
    for arg in command.args {
        try line.Push(" ")
        try Quote(mut line, arg)
    }
    joined := line.Done()
    if Utf16Units(joined) >= MaxCommandUnits {
        fail InvalidRule(reason: "command line passes 32,766 UTF-16 units")
    }
    return joined
}

// Quote appends arg in quotes. A run of backslashes is doubled where a quote
// follows it, and a quote inside gets one more.
Quote(line: mut Text, arg: str): OutOfMemory!void {
    try line.Push("\"")
    var slashes := 0
    var start := 0
    for i, c in arg.AsBytes() {
        if c == b'\\' {
            slashes += 1
            continue
        }
        if c == b'"' {
            try line.Push(arg[start..i])
            for _ in 0..slashes + 1 {
                try line.Push("\\")
            }
            start = i
        }
        slashes = 0
    }
    try line.Push(arg[start..])
    for _ in 0..slashes {
        try line.Push("\\")
    }
    try line.Push("\"")
}

Utf16Units(s: str): int {
    var n := 0
    for b in s.AsBytes() {
        // Each scalar has one byte that does not continue it, and those of
        // four bytes take two units.
        n += if b >= 0xF0 { 2 } else if b & 0xC0 != 0x80 { 1 } else { 0 }
    }
    return n
}
