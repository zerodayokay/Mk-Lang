// Why: an untrusted program is contained only if every restriction holds
// before its first instruction, and only while something bounds what it may
// use and ends it.
//
// What: AppContainer.Run, and ConfinedResult with its ConfinedEnd.
// NotConfined names a restriction that Windows did not report.
//
// How: Run joins this Kit's job and restricted token with a container at
// process creation, compares what Windows reports with what was asked while
// the child is suspended, and only then lets it run under supervision.

import confine
import src.confine.record
import std.time

// The exit codes that Windows gives a process for an unhandled exception.
const CrashFirst: u32 = 0x8000_0000
const CrashPast: u32 = 0xF000_0000

// A restricted token keeps only the privilege to pass through directories.
const KeptPrivileges: int = 1

/// Windows did not report a restriction that was asked for, so the child
/// was ended before it ran. rule names the restriction.
export error NotConfined(rule: str)

/// Why a run ended.
export enum ConfinedEnd {
    /// The program ended by itself with this code, and any process it had
    /// started has ended as well. A nonzero code is its own report of
    /// failure. An Mk panic is 101.
    Exited(code: u32)
    /// The program ended with an exception code, 0x80000000 to 0xEFFFFFFF,
    /// such as 0xC0000005 for an access violation.
    Crashed(code: u32)
    /// The run took longer than wall.
    Deadline
    /// Standard output passed output_bytes.
    OutputLimit
    /// Standard error passed error_bytes.
    ErrorLimit
    /// A process asked for memory past memory_bytes.
    Memory
    /// The run wrote more than written_bytes. The program may have ended by
    /// itself before that was seen.
    WriteLimit
    /// The run used more processor time than processor allows. The program may
    /// have ended by itself before that was seen.
    ProcessorLimit
    /// io was cancelled.
    Canceled
}

impl Format for ConfinedEnd {
    /// Prints the reason in words, with the code in decimal for Exited and
    /// in hexadecimal for Crashed.
    Format(&self, w: mut Writer): WriteError!void {
        match *self {
            .Exited(code) { try Print(mut w, "exited {code}", (code)) }
            .Crashed(code) { try Print(mut w, "crashed 0x{code:08x}", (code)) }
            .Deadline { try w.Str("deadline") }
            .OutputLimit { try w.Str("output limit") }
            .ErrorLimit { try w.Str("error limit") }
            .Memory { try w.Str("memory") }
            .WriteLimit { try w.Str("write limit") }
            .ProcessorLimit { try w.Str("processor limit") }
            .Canceled { try w.Str("canceled") }
        }
    }
}

/// What is known after a run. No process of it is left. The streams are
/// bytes an untrusted program chose: check them before use.
export struct ConfinedResult {
    export end: ConfinedEnd
    /// Standard output, at most output_bytes, up to the point where the run
    /// ended.
    export output: []u8
    /// Standard error, at most error_bytes.
    export errors: []u8
    /// The most private memory the processes of the run had committed together,
    /// so without what ConfinedLimits.memory_bytes leaves out. After Memory it
    /// can be above memory_bytes by up to the size of the request that Windows
    /// refused, which it may count as well.
    export peak_memory_bytes: u64
    /// The bytes that all processes of the run passed to Windows in write calls
    /// that finished, also to a file that no longer has a name, to a pipe and
    /// to the two output streams. A place written twice counts twice. What the
    /// program changed through a mapped file is missing, and so is a length
    /// that it gave a file without writing. After a bound or a cancellation a
    /// write that was still under way is missing too, although its bytes can be
    /// in the file.
    export written_bytes: u64
    /// The user and kernel time of all processes of the run, ended ones
    /// included. Waiting is not in it, whether for a file, for another program or
    /// for a processor. It is the greater of two counts: what Windows charged to
    /// all of them, a whole tick of the system clock at a time, and what the
    /// cycles of the program itself come to. The second needs a processor whose
    /// counter keeps one rate. Without it a short run can show 0, and a program
    /// that pauses at each tick far less than it used.
    export processor: time.Duration
    /// From the program's first instruction until its last process ended.
    export elapsed: time.Duration
}

/// Runs a program in this container until it and everything it started have
/// ended, or until a bound ends them, and returns why it ended with what it
/// wrote. input becomes its standard input, which is then closed.
///
/// The child has the container's access and nothing else: a restricted token
/// without privileges, only the named capabilities, only the three streams
/// and the named handles, no console, and the job with its limits from its
/// first instruction on. Each of these that Windows can report is read back
/// before the child runs, and NotConfined is a mismatch. The job ends with
/// this process, however this process ends, so no child outlives it.
///
/// Windows cannot report the list of handles or the missing console, so
/// those two are set and not read back. Starting the program does not count
/// against wall and is not cut short by a cancellation. A first start can
/// take seconds while Windows scans the file.
///
/// Passing a bound, a crash and a cancellation of io are results, not
/// errors. InvalidRule is an input over input_bytes or anything
/// PreviewConfined refuses. OsFailed is a refusal by Windows, with code 2
/// when exe is missing or the profile is not registered, and code 267 when
/// dir is no directory.
///
/// Holds a blocking-pool thread while it waits, not a carrier. Allocates
/// output_bytes + error_bytes and the text of the command in a, where the
/// result lives.
export AppContainer.Run(
    &self,
    a: &Arena,
    io: Io,
    command: &ConfinedCommand,
    limits: ConfinedLimits,
    input: []u8,
): Error|NotConfined!ConfinedResult from a {
    plan := try Current.PreviewConfined(a, command, limits)
    if input.Len() > limits.input_bytes {
        fail InvalidRule(reason: "input passes input_bytes")
    }
    // One byte past each bound is enough to see it passed.
    output := try a.Slice[u8](limits.output_bytes + 1)
    errors := try a.Slice[u8](limits.error_bytes + 1)
    job := try CreateJob(a, io, "", plan.job)
    defer { _ = job.Close(io) }
    token := try CreateRestrictedToken(
        io,
        TokenDisableMaxPrivilege | TokenLua,
        IntegrityLow,
        false,
    )
    defer { _ = token.Close(io) }
    request := RequestOf(self, command, &plan, &job, &token)
    var child := try LaunchChecked(a, io, &request, &job, plan.job)
    defer child.Close()
    outcome := child.Supervise(
        io,
        input,
        output,
        errors,
        limits.wall.Nanos(),
        limits.written_bytes,
        if most := limits.processor { some(most.Nanos()) } else { none },
    ) else e fail Lift(e)
    return ConfinedResult(
        end: EndOf(outcome.ending, outcome.exit_code),
        output: output[0..Min(outcome.output, limits.output_bytes)],
        errors: errors[0..Min(outcome.errors, limits.error_bytes)],
        written_bytes: outcome.written,
        processor: time.Nanos(outcome.processor_ns),
        peak_memory_bytes: try job.PeakMemory(a, io),
        elapsed: time.Nanos(outcome.elapsed_ns),
    )
}

RequestOf(
    container: &AppContainer,
    command: &ConfinedCommand,
    plan: &ConfinedPreview,
    job: &WinJob,
    token: &WinRestrictedToken,
): record.Request from container, command, plan {
    return record.Request(
        exe: command.exe,
        command_line: plan.command_line,
        environment: command.env,
        dir: command.dir,
        container: container.sid,
        capabilities: command.capabilities,
        handles: command.handles,
        job: job.handle,
        token: token.handle,
        deny_children: plan.denies_children,
        deny_win32k: plan.denies_win32k,
    )
}

// LaunchChecked creates the child suspended and gives it back only when it
// and its job have what was asked. Otherwise it ends the child unrun.
LaunchChecked(
    a: &Arena,
    io: Io,
    request: &record.Request,
    job: &WinJob,
    limits: WinJobLimits,
): Error|NotConfined!confine.Child {
    child := confine.Launch(a, io, request) else e fail Lift(e)
    onerr child.Close()
    seen := child.Confinement(a, io, request) else e fail Lift(e)
    try CheckConfined(request, &seen)
    try CheckJob(limits, try job.QueryLimits(a, io))
    return child
}

// CheckConfined compares the suspended child with its request.
CheckConfined(asked: &record.Request, seen: &record.Confinement): NotConfined!void {
    sid := seen.container else fail NotConfined(rule: "container")
    if sid != asked.container {
        fail NotConfined(rule: "container")
    }
    if seen.capabilities != asked.capabilities.Len() || !seen.has_capabilities {
        fail NotConfined(rule: "capabilities")
    }
    if seen.integrity_rid > IntegrityLow {
        fail NotConfined(rule: "integrity level")
    }
    if seen.elevated {
        fail NotConfined(rule: "administrator rights")
    }
    if seen.privileges > KeptPrivileges {
        fail NotConfined(rule: "privileges")
    }
    if !seen.in_job || seen.ui_flags != JobUiLimitAll {
        fail NotConfined(rule: "job")
    }
    if asked.deny_children && !seen.denies_children {
        fail NotConfined(rule: "child process policy")
    }
    if asked.deny_win32k && !seen.denies_win32k {
        fail NotConfined(rule: "win32k policy")
    }
}

CheckJob(asked: WinJobLimits, seen: WinJobLimits): NotConfined!void {
    if seen.active_process_limit != asked.active_process_limit {
        fail NotConfined(rule: "process count")
    }
    if seen.job_mem_bytes != asked.job_mem_bytes {
        fail NotConfined(rule: "memory limit")
    }
    if !seen.kill_on_job_close || !seen.die_on_unhandled_exception {
        fail NotConfined(rule: "job")
    }
}

EndOf(ending: record.Ending, code: u32): ConfinedEnd {
    return match ending {
        .Ended {
            if code >= CrashFirst && code < CrashPast {
                ConfinedEnd.Crashed(code)
            } else {
                ConfinedEnd.Exited(code)
            }
        }
        .Deadline { ConfinedEnd.Deadline }
        .OutputLimit { ConfinedEnd.OutputLimit }
        .ErrorLimit { ConfinedEnd.ErrorLimit }
        .Memory { ConfinedEnd.Memory }
        .WriteLimit { ConfinedEnd.WriteLimit }
        .ProcessorLimit { ConfinedEnd.ProcessorLimit }
        .Canceled { ConfinedEnd.Canceled }
    }
}

Min(x: int, y: int): int {
    return if x < y { x } else { y }
}
