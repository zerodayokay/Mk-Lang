// Why: a confined child can still hang, flood a stream, exhaust memory or
// leave descendants behind, and its supervisor has to end all of that.
//
// What: Child.Supervise, which starts a checked child, feeds and drains its
// streams within the given bounds and returns once its job is empty.
//
// How: one pool thread waits on the child's completion port, where every
// finished transfer, every message of the job and a cancellation arrive in
// order. Windows says nothing dependable about bytes written or processor time
// used, so a run with a limit for either asks the job again and again. A bound
// that is passed ends the whole job. No buffer is given back while Windows may
// still write to it.

import c.windows
import src.confine.record
import std.atomic
import std.raw
import std.runtime
import std.sync

// A message of the job can be lost, so an idle wait ends this often to ask.
const IdleMs: i64 = 1000

// With a limit for written bytes or processor time a wait ends this often to
// look at them. The usual system timer makes it about 16.
const LookMs: i64 = 10
const ReapMs: i64 = 10_000
const NanosPerMs: i64 = 1_000_000
const NanosPerSecond: i64 = 1_000_000_000

// Windows counts processor time in units of 100 ns.
const NanosPerUnit: i64 = 100
const MaxTransfer: int = 1 << 30
const ResumeFailed: u32 = 0xFFFF_FFFF

// Stream is one of our pipe ends and the single transfer it may have under
// way. Windows writes to call and to base[used..len] while pending is true,
// so a Stream stays where it is until its transfer has come back.
struct Stream {
    pipe: uint
    base: uint
    len: int
    used: int
    pending: bool
    call: windows.Overlapped
}

StreamOf(pipe: uint, base: uint, len: int): Stream {
    return Stream(pipe, base, len, used: 0, pending: false, call: Zero[windows.Overlapped]())
}

// Begin starts the next transfer. It gives 0 while that is under way, else
// the error that kept it from starting.
Stream.Begin(mut self, writes: bool): i64 {
    left := self.len - self.used
    size := Cast[u32](if left > MaxTransfer { MaxTransfer } else { left })
    self.call = Zero[windows.Overlapped]()
    unsafe "kernel32; base[used..len] and call outlive the transfer, which Settle waits for" {
        at := raw.FromAddr[void](self.base + Cast[uint](self.used))
        call := raw.OfMut(mut self.call)
        ok := if writes {
            windows.WriteFile(Address(self.pipe), at, size, raw.Null[u32](), call)
        } else {
            windows.ReadFile(Address(self.pipe), at, size, raw.Null[u32](), call)
        }
        code := if ok != 0 { 0 } else { LastError() }
        self.pending = code == 0 || code == i64(windows.ErrorIoPending)
        return if self.pending { 0 } else { code }
    }
}

Stream.Cancel(mut self) {
    if self.pending {
        unsafe "kernel32; a transfer that finished already makes this call fail harmlessly" {
            _ = windows.CancelIoEx(Address(self.pipe), raw.OfMut(mut self.call))
        }
    }
}

// IsClosed is whether code says that the other end of a pipe is gone. That
// ends a stream. Any other error is a failure of the run.
IsClosed(code: i64): bool {
    return code == i64(windows.ErrorBrokenPipe) || code == i64(windows.ErrorNoData) ||
        code == i64(windows.ErrorPipeNotConnected)
}

// Event is one packet of the port. code is the error of a failed transfer,
// else 0.
struct Event {
    key: u64
    count: u32
    code: i64
}

// Watch is the state of one supervision, in Supervise's frame. code and op
// say which Windows call failed when code is not 0.
struct Watch {
    process: uint
    thread: uint
    job: uint
    port: uint
    input: Stream
    output: Stream
    errors: Stream
    wall_ns: i64
    written_limit: ?u64
    written: u64
    processor_limit_ns: ?i64
    processor_ns: i64
    steady: bool
    start: Moment
    ending: record.Ending
    stopped: bool
    empty: bool
    exit_code: u32
    elapsed_ns: i64
    code: i64
    op: str
}

/// Starts the child and waits until its job is empty, or empties the job
/// when a bound is passed: wall_ns of time, a full output or errors buffer,
/// the job's memory limit, or a cancellation of io. A full buffer counts as
/// passed, so give each one byte more than its bound. With written_limit the
/// job is also emptied when it has written more bytes than that, and with
/// processor_limit_ns when it was charged more user and kernel time. Call it
/// once.
export Child.Supervise(
    mut self,
    io: Io,
    input: []u8,
    output: mut []u8,
    errors: mut []u8,
    wall_ns: i64,
    written_limit: ?u64,
    processor_limit_ns: ?i64,
): record.Failed!record.Outcome {
    var w := Watch(
        process: self.process,
        thread: self.thread,
        job: self.job,
        port: self.port,
        input: StreamOf(self.input, 0, input.Len()),
        output: StreamOf(self.output, 0, output.Len()),
        errors: StreamOf(self.errors, 0, errors.Len()),
        wall_ns,
        written_limit,
        written: 0,
        processor_limit_ns,
        processor_ns: 0,
        steady: HasSteadyCounter(),
        start: Zero[Moment](),
        ending: record.Ending.Ended,
        stopped: false,
        empty: false,
        exit_code: 0,
        elapsed_ns: 0,
        code: 0,
        op: "",
    )
    // The pool thread closes the input pipe as soon as the child has it all.
    self.input = 0
    ended := Ended(flag: atomic.AtomicBool.New(false), wake: sync.Notify.New())
    unsafe "w and the three buffers outlive the scope, which waits for the pool thread and the watcher" {
        w.input.base = raw.Addr(raw.Data(input))
        w.output.base = raw.Addr(raw.DataMut(output))
        w.errors.base = raw.Addr(raw.DataMut(errors))
        scope s := io.Scope() {
            s.go TellCancel(io, &ended, w.port)
            // The watcher reports a cancellation, so this call is never cut.
            ran := runtime.Blocking(io.NoCancel(), raw.Addr(raw.OfMut(mut w)), RunAt) else { 0 }
            if ran == 0 {
                CloseRaw(w.input.pipe)
                w.Fail(ErrorOperationAborted, "Supervise")
            }
            ended.flag.Store(true)
            ended.wake.NotifyOne()
        }
    }
    if w.code != 0 {
        fail record.Failed(code: w.code, op: w.op)
    }
    return record.Outcome(
        ending: w.ending,
        exit_code: w.exit_code,
        output: w.output.used,
        errors: w.errors.used,
        written: w.written,
        processor_ns: w.processor_ns,
        elapsed_ns: w.elapsed_ns,
    )
}

// Ended says that the pool thread is done.
struct Ended {
    flag: atomic.AtomicBool
    wake: sync.Notify
}

// TellCancel turns a cancellation of io into a packet of the port.
TellCancel(io: Io, ended: &Ended, port: uint) {
    for !ended.flag.Load() {
        ended.wake.Wait(io) else {
            unsafe "kernel32; Supervise keeps the port open until this task has ended" {
                _ = windows.PostQueuedCompletionStatus(
                    Address(port),
                    0,
                    KeyCancel,
                    raw.Null[windows.Overlapped](),
                )
            }
            return
        }
    }
}

RunAt(watch: uint): uint {
    unsafe "watch is the address of the Watch in the frame that waits for this call" {
        (mut *raw.FromAddr[Watch](watch)).Run()
    }
    return watch
}

// Run is Supervise on the pool thread.
Watch.Run(mut self) {
    self.start = MomentNow()
    self.Check(self.output.Begin(false), "ReadFile")
    self.Check(self.errors.Begin(false), "ReadFile")
    self.Feed()
    self.Resume()
    // The end of the time to run, then of the time to end.
    var limit := self.wall_ns
    idle_ms := if self.HasCounted() { LookMs } else { IdleMs }
    for {
        now := NowNs() - self.start.ns
        if !self.empty {
            self.elapsed_ns = now
            if now >= limit {
                if self.stopped {
                    self.Fail(i64(windows.WaitTimeout), "TerminateJobObject")
                    break
                }
                self.Stop(record.Ending.Deadline)
            }
            if self.stopped && limit == self.wall_ns {
                limit = now + ReapMs * NanosPerMs
            }
        }
        // An empty job starts no transfer, so a port with nothing more to
        // say has said everything.
        event := self.Next(if self.empty { 0 } else { WaitMs(limit - now, idle_ms) }) else {
            if self.empty {
                break
            }
            self.Look()
            continue
        }
        self.Take(event)
        // A busy port must not keep the job from being looked at.
        if self.HasCounted() {
            self.Look()
        }
    }
    self.Settle()
    CloseRaw(self.input.pipe)
    self.input.pipe = 0
    if self.code == 0 {
        self.ReadStatus()
        // A last count, now that Windows is done with the process itself.
        self.Look()
    }
}

// HasCounted is whether the run has a limit that only the counts of the job
// show to be passed.
Watch.HasCounted(&self): bool {
    return self.written_limit.IsSome() || self.processor_limit_ns.IsSome()
}

Watch.Fail(mut self, code: i64, op: str) {
    if self.code == 0 {
        self.code = code
        self.op = op
    }
}

Watch.Resume(mut self) {
    unsafe "kernel32; the suspended thread belongs to the child" {
        if windows.ResumeThread(Address(self.thread)) == ResumeFailed {
            self.Fail(LastError(), "ResumeThread")
            self.Stop(record.Ending.Ended)
        }
    }
}

// WaitMs is how long to wait for a packet with left_ns to go, but no longer
// than idle_ms. The time to run can be the greatest i64, so nothing is added
// to it.
WaitMs(left_ns: i64, idle_ms: i64): u32 {
    if left_ns <= 0 {
        return 0
    }
    if left_ns >= idle_ms * NanosPerMs {
        return Cast[u32](idle_ms)
    }
    return Cast[u32]((left_ns + NanosPerMs - 1) / NanosPerMs)
}

Watch.Next(&self, wait_ms: u32): ?Event {
    var count: u32 = 0
    var key: u64 = 0
    unsafe "kernel32; the packet's pointer is compared with null and never followed" {
        var call := raw.Null[windows.Overlapped]()
        ok := windows.GetQueuedCompletionStatus(
            Address(self.port),
            raw.OfMut(mut count),
            raw.OfMut(mut key),
            raw.OfMut(mut call),
            wait_ms,
        ) != 0
        if !ok && raw.IsNull(call) {
            return none
        }
        return some(Event(key, count, code: if ok { 0 } else { LastError() }))
    }
}

Watch.Take(mut self, event: Event) {
    if event.key == KeyInput {
        self.input.pending = false
        self.input.used += Cast[int](event.count)
        // A child that closed its input early wants no more of it.
        if event.code != 0 {
            self.input.used = self.input.len
            self.Check(event.code, "WriteFile")
        }
        self.Feed()
    } else if event.key == KeyOutput {
        self.Check(Drain(mut self.output, event, self.stopped), "ReadFile")
        if self.output.used == self.output.len {
            self.Stop(record.Ending.OutputLimit)
        }
    } else if event.key == KeyErrors {
        self.Check(Drain(mut self.errors, event, self.stopped), "ReadFile")
        if self.errors.used == self.errors.len {
            self.Stop(record.Ending.ErrorLimit)
        }
    } else if event.key == KeyCancel {
        self.Stop(record.Ending.Canceled)
    } else if event.key == KeyJob {
        message := Cast[i32](event.count)
        if message == windows.JobObjectMsgJobMemoryLimit || message == windows.JobObjectMsgProcessMemoryLimit {
            self.Stop(record.Ending.Memory)
        } else if message == windows.JobObjectMsgActiveProcessZero {
            self.Look()
        }
    }
}

// Drain accounts for a finished read and starts the next one while the
// buffer has room. It gives 0, or the error that ended the stream. What
// arrives after the end is not counted.
Drain(s: mut Stream, event: Event, stopped: bool): i64 {
    s.pending = false
    if event.code != 0 || stopped {
        return event.code
    }
    s.used += Cast[int](event.count)
    return if s.used == s.len { 0 } else { s.Begin(false) }
}

// Check ends the run for an error that says more than that the other end of
// a pipe is gone.
Watch.Check(mut self, code: i64, op: str) {
    if code != 0 && !IsClosed(code) {
        self.Fail(code, op)
        self.Stop(record.Ending.Ended)
    }
}

// Feed writes what is left of the input, or closes the pipe so that the
// child reads its end.
Watch.Feed(mut self) {
    if self.input.pending || self.input.pipe == 0 {
        return
    }
    if self.input.used < self.input.len && !self.stopped {
        self.Check(self.input.Begin(true), "WriteFile")
        if self.input.pending {
            return
        }
    }
    CloseRaw(self.input.pipe)
    self.input.pipe = 0
}

// Stop ends every process of the job. The first reason stands.
Watch.Stop(mut self, ending: record.Ending) {
    if self.stopped {
        return
    }
    self.stopped = true
    self.ending = ending
    unsafe "kernel32; the job is open, and ending an empty job does nothing" {
        _ = windows.TerminateJobObject(Address(self.job), KilledExitCode)
    }
}

// Look asks the job itself whether it is empty, since its messages can be
// lost when the system is short of memory, and what it has written and used of
// the processors, since Windows acts on limits for those late or never. It asks
// the child for its cycles as well, which no pause hides.
Watch.Look(mut self) {
    var usage := Zero[windows.JobobjectBasicAndIoAccountingInformation]()
    unsafe "kernel32; usage is exactly the queried record" {
        if windows.QueryInformationJobObject(
            Address(self.job),
            windows.JobObjectBasicAndIoAccountingInformationConst,
            raw.PtrCast[
                windows.JobobjectBasicAndIoAccountingInformation,
                void,
            ](raw.OfMut(mut usage)),
            Cast[u32](SizeOf[windows.JobobjectBasicAndIoAccountingInformation]()),
            raw.Null[u32](),
        ) == 0 {
            self.Fail(LastError(), "QueryInformationJobObject")
            self.Stop(record.Ending.Ended)
            return
        }
    }
    var spent_ns: i64 = 0
    if self.steady {
        cycles := CyclesOf(self.process) else {
            self.Fail(LastError(), "QueryProcessCycleTime")
            self.Stop(record.Ending.Ended)
            return
        }
        spent_ns = SpentNs(cycles, self.start, MomentNow())
    }
    self.Weigh(&usage, spent_ns)
}

// Weigh takes over what the job counted and compares it with the limits. Each
// count includes every process that has ended. A write counts once it has
// finished. Processor time is charged to a thread that is running when the
// system clock ticks, a whole tick at once, so it is too little for a child that
// pauses then. spent_ns is what the child's cycles say, and the greater counts.
Watch.Weigh(
    mut self,
    usage: &windows.JobobjectBasicAndIoAccountingInformation,
    spent_ns: i64,
) {
    basic := &usage.basic_info
    if basic.active_processes == 0 && !self.empty {
        // Run last looked at the clock before it waited for this.
        self.elapsed_ns = NowNs() - self.start.ns
        self.empty = true
    }
    self.written = usage.io_info.write_transfer_count
    units := i64(basic.total_user_time.QuadPart()) + i64(basic.total_kernel_time.QuadPart())
    charged_ns := units * NanosPerUnit
    self.processor_ns = if spent_ns > charged_ns { spent_ns } else { charged_ns }
    if limit := self.written_limit {
        if self.written > limit {
            self.Stop(record.Ending.WriteLimit)
        }
    }
    if limit := self.processor_limit_ns {
        if self.processor_ns > limit {
            self.Stop(record.Ending.ProcessorLimit)
        }
    }
}

// Settle takes back every transfer, so that no buffer is written to later.
// Windows completes each cancelled transfer through the port.
Watch.Settle(mut self) {
    self.input.Cancel()
    self.output.Cancel()
    self.errors.Cancel()
    for self.input.pending || self.output.pending || self.errors.pending {
        event := self.Next(windows.Infinite) else continue
        if event.key == KeyInput {
            self.input.pending = false
        } else if event.key == KeyOutput {
            self.output.pending = false
        } else if event.key == KeyErrors {
            self.errors.pending = false
        }
    }
}

// ReadStatus takes the exit code of the child, whose job is empty.
Watch.ReadStatus(mut self) {
    unsafe "kernel32; the process handle is open and the process has ended" {
        if windows.WaitForSingleObject(Address(self.process), Cast[u32](ReapMs)) != 0 {
            self.Fail(i64(windows.WaitTimeout), "WaitForSingleObject")
        } else if windows.GetExitCodeProcess(
            Address(self.process),
            raw.OfMut(mut self.exit_code),
        ) == 0 {
            self.Fail(LastError(), "GetExitCodeProcess")
        }
    }
}

// NowNs is the monotonic clock. The pool thread has no Io to ask.
NowNs(): i64 {
    var ticks: i64 = 0
    var rate: i64 = 0
    unsafe "kernel32; both calls fill one 8-byte integer and cannot fail" {
        _ = windows.QueryPerformanceCounter(raw.PtrCast[
            i64,
            windows.LargeInteger,
        ](raw.OfMut(mut ticks)))
        _ = windows.QueryPerformanceFrequency(raw.PtrCast[
            i64,
            windows.LargeInteger,
        ](raw.OfMut(mut rate)))
    }
    return ticks / rate * NanosPerSecond + ticks % rate * NanosPerSecond / rate
}
