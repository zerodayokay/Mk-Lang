// Why: an embedder needs a way to distinguish a refused worker, a lost
// callback context and an unavailable diagnostic channel.
// What: small, independently runnable host checks, including a deliberate
// process exit for supervisors to verify.
// How: join the worker before reading its result. Exercise the report
// path with a fixed record and an invalid filename, never a process dump.

import src.host
import std.atomic
import std.runtime

var WorkerOk: atomic.Atomic[u32] = atomic.Atomic[u32].New(0)

SameTask(lo: uint, hi: uint, thread: u64): bool {
    bounds := runtime.StackBounds()
    return runtime.TaskIo().IsSome() && bounds.lo == lo && bounds.hi == hi && thread == runtime.ThreadId()
}

// Register unknown foreign bounds around a callback that knows its own
// stack. Registration alone must not change the worker's native bounds.
// Actual stack switching is a separate std.runtime integration test.
CheckWorker(io: Io) {
    _ = io
    bounds := runtime.StackBounds()
    if bounds.hi <= bounds.lo { return }
    thread := runtime.ThreadId()
    outer := runtime.EnterExternalStack(0, 0)
    var nested := false
    runtime.WithExternalStack(bounds.lo, bounds.hi, fn() {
        nested = SameTask(bounds.lo, bounds.hi, thread)
    })
    parent := SameTask(bounds.lo, bounds.hi, thread)
    outer.Leave()
    if nested && parent && SameTask(bounds.lo, bounds.hi, thread) {
        WorkerOk.Store(1, atomic.Release)
    }
}

CheckReport(): bool {
    // An empty filename cannot name a file. A successful write would
    // mean the host silently chose a destination on behalf of the caller.
    runtime.WriteDump("") else e {
        match e {
            runtime.Unsupported { return true }
            runtime.OsError(code) { return Target.os == Os.Windows && code != 0 }
            _ { return false }
        }
    }
    return false
}

Notice(info: &runtime.PanicInfo) {
    runtime.FaultWriteStderr(info.file.AsBytes())
    runtime.FaultWriteStderr(": ".AsBytes())
    runtime.FaultWriteStderr(info.message.AsBytes())
    runtime.FaultWriteStderr("\n".AsBytes())
}

Doctor(sys: &System): Problem!void {
    if sys.args.Len() != 3 { fail Invalid }
    match sys.args[2] {
        "worker" {
            WorkerOk.Store(0, atomic.Release)
            j := runtime.TryThread(sys.io, CheckWorker) else fail Unavailable
            JoinWorker(j, sys.io)
            if WorkerOk.Load(atomic.Acquire) != 1 { fail Disagree }
            try sys.Print("worker joined, task and stack bounds preserved\n")
        }
        "unwind" {
            if !try host.CheckUnwind() { fail Disagree }
            try sys.Print("unwind table refused after decommit\n")
        }
        "observer" {
            if !host.CheckObserver() { fail Disagree }
            try sys.Print("observer passed the sample and left the original intact\n")
        }
        "report" | "exit" {
            if !CheckReport() { fail Disagree }
            note := runtime.PanicInfo(
                code: 73,
                file: "wordlab",
                line: 0,
                column: 0,
                message: "diagnostic channel ready",
            )
            Notice(&note)
            if sys.args[2] == "exit" { runtime.FaultExit(note.code) }
            try sys.Print("no dump written\n")
        }
        _ { fail Invalid }
    }
}
