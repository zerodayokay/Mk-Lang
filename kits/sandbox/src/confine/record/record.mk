// Why: the portable half of the kit and each target's half pass a launch and
// its result between them, so both must name the same types.
//
// What: Failed and Error, Request, Confinement, Ending and Outcome.
//
// How: plain records with no system call, so every target compiles them and
// a test can build any state that Windows might report.

/// A Windows call failed. code is its Win32 error, or the HRESULT when that
/// wraps no Win32 error.
export error Failed(code: i64, op: str)

/// Every way an operation of the confine modules fails.
export type Error = Failed | OutOfMemory

/// What to start and how to confine it. Every restriction is applied at
/// creation. container and capabilities are SIDs in text form. job is a job
/// object with no process in it yet. token is a restricted primary token of
/// this process, and handles are open, inheritable handles of it. No text
/// holds a NUL.
export struct Request {
    export exe: str
    export command_line: str
    export environment: []str
    export dir: str
    export container: str
    export capabilities: []str
    export handles: []uint
    export job: uint
    export token: uint
    export deny_children: bool
    export deny_win32k: bool
}

/// What Windows reports about a child that has not run yet.
export struct Confinement {
    /// The container's SID, or none when the child is not in a container.
    export container: ?str
    /// How many capabilities its token holds.
    export capabilities: int
    /// Whether each requested capability is among them.
    export has_capabilities: bool
    /// The relative id of its integrity level.
    export integrity_rid: u32
    /// Whether its token holds administrator rights.
    export elevated: bool
    /// How many privileges its token holds.
    export privileges: int
    /// Whether it is in the job of its Request.
    export in_job: bool
    /// The user interface restrictions of that job.
    export ui_flags: u32
    /// Whether it is refused a child process.
    export denies_children: bool
    /// Whether it is refused the window manager's part of the kernel.
    export denies_win32k: bool
}

/// Why supervision stopped.
export enum Ending {
    Ended
    Deadline
    OutputLimit
    ErrorLimit
    Memory
    WriteLimit
    ProcessorLimit
    Canceled
}

/// What is known once no process of the job is left. output and errors are
/// bytes stored in the caller's buffers. written and processor_ns are the job's
/// own counts of what its processes wrote anywhere and of the user and kernel
/// time they were charged.
export struct Outcome {
    export ending: Ending
    export exit_code: u32
    export output: int
    export errors: int
    export written: u64
    export processor_ns: i64
    export elapsed_ns: i64
}
