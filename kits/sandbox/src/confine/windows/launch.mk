// Why: a process must be confined before its first instruction, or it never
// was. A restriction added after the start leaves a window.
//
// What: Child, and Launch, which creates a suspended child with every
// restriction in place.
//
// How: one attribute list carries the container, the job, the inherited
// handles and the creation policies. The streams are overlapped named pipes
// on a completion port of the child's own, which also receives the job's
// messages. A call that can block runs on the blocking pool.

import c.windows
import src.confine.record
import std.atomic
import std.raw
import std.runtime

// The completion keys of the child's port.
const KeyInput: u64 = 1
const KeyOutput: u64 = 2
const KeyErrors: u64 = 3
const KeyJob: u64 = 4
const KeyCancel: u64 = 5

const PipeBytes: u32 = 65536
const PipeNameTries: int = 16
const ErrorAccessDenied: i64 = 5
const MaxAttributes: u32 = 5
const MaxStreams: int = 3
const ErrorOperationAborted: i64 = 995
const KilledExitCode: u32 = 1

// Each pipe of this process gets a name of its own. The count orders nothing.
var PipeNames: atomic.AtomicInt = atomic.AtomicInt.New(0)

/// A child process with this process's ends of its streams. Close ends it if
/// it still runs and releases every handle but the job, which it borrows.
export linear struct Child {
    process: uint
    thread: uint
    port: uint
    job: uint
    input: uint
    output: uint
    errors: uint
    /// The process id, for display.
    export pid: u32
}

// Creation is one CreateProcessAsUserW call for the blocking pool: the
// addresses of its arguments, then the new process, or none and why.
struct Creation {
    token: uint
    exe: uint
    line: uint
    environment: uint
    dir: uint
    startup: uint
    flags: u32
    process: uint
    thread: uint
    pid: u32
    code: i64
}

Create(c: Creation): Creation {
    var made := Zero[windows.ProcessInformation]()
    var done := c
    unsafe "Launch waits for this call, so every address in c names live memory of its frame or arena" {
        ok := windows.CreateProcessAsUserW(
            Address(c.token),
            raw.FromAddr[u16](c.exe),
            raw.FromAddr[u16](c.line),
            raw.Null[windows.SecurityAttributes](),
            raw.Null[windows.SecurityAttributes](),
            1,
            c.flags,
            raw.FromAddr[void](c.environment),
            raw.FromAddr[u16](c.dir),
            raw.FromAddr[windows.Startupinfow](c.startup),
            raw.OfMut(mut made),
        )
        if ok == 0 {
            done.code = LastError()
            return done
        }
        done.process = raw.Addr(made.h_process)
        done.thread = raw.Addr(made.h_thread)
    }
    done.pid = made.dw_process_id
    return done
}

struct Pipe {
    ours: uint
    theirs: uint
}

Pipe.Close(self) {
    CloseRaw(self.ours)
    CloseRaw(self.theirs)
}

// MakePipe makes one stream: ours overlapped and on port under key, theirs
// an ordinary inheritable handle. The first-instance flag means no other
// process can own the name, and a second client finds the pipe busy, so a
// racing process can only make this fail.
MakePipe(a: &Arena, port: uint, key: u64, child_reads: bool): record.Error!Pipe {
    direction := if child_reads { windows.PipeAccessOutbound } else { windows.PipeAccessInbound }
    // Runtimes ask a stream for its pipe mode, which takes attribute rights.
    access := if child_reads {
        windows.GenericRead | Cast[u32](windows.FileWriteAttributes)
    } else {
        Cast[u32](windows.GenericWrite | windows.FileReadAttributes)
    }
    var attributes := windows.SecurityAttributes(
        n_length: Cast[u32](SizeOf[windows.SecurityAttributes]()),
        b_inherit_handle: 1,
        ..zero
    )
    unsafe "kernel32; the name is terminated and both ends are owned here until returned" {
        pid := windows.GetCurrentProcessId()
        for attempt in 0..PipeNameTries {
            n := PipeNames.Add(1)
            name := try Wide(a, try a.Fmt("\\\\.\\pipe\\mk-sandbox-{pid}-{n}"))
            ours := windows.CreateNamedPipeW(
                raw.Data(name),
                Cast[u32](direction | windows.FileFlagOverlapped | windows.FileFlagFirstPipeInstance),
                Cast[u32](windows.PipeRejectRemoteClients),
                1,
                PipeBytes,
                PipeBytes,
                0,
                raw.Null[windows.SecurityAttributes](),
            )
            if raw.Addr(ours) == windows.InvalidHandleValue {
                code := LastError()
                if code == ErrorAccessDenied && attempt + 1 < PipeNameTries {
                    continue // another process holds this name
                }
                fail record.Failed(code, op: "CreateNamedPipeW")
            }
            theirs := windows.CreateFileW(
                raw.Data(name),
                access,
                0,
                raw.OfMut(mut attributes),
                Cast[u32](windows.OpenExisting),
                0,
                raw.Null[void](),
            )
            if raw.Addr(theirs) == windows.InvalidHandleValue {
                code := LastError()
                CloseRaw(raw.Addr(ours))
                fail record.Failed(code, op: "CreateFileW")
            }
            pipe := Pipe(ours: raw.Addr(ours), theirs: raw.Addr(theirs))
            if raw.IsNull(windows.CreateIoCompletionPort(ours, Address(port), key, 0)) {
                code := LastError()
                pipe.Close()
                fail record.Failed(code, op: "CreateIoCompletionPort")
            }
            return pipe
        }
    }
    fail record.Failed(code: ErrorAccessDenied, op: "CreateNamedPipeW")
}

// MakePort makes the child's completion port and has job report to it.
MakePort(job: uint): record.Failed!Handle {
    unsafe "kernel32; the association is a live record of the size passed" {
        h := windows.CreateIoCompletionPort(
            Address(windows.InvalidHandleValue),
            raw.Null[void](),
            0,
            1,
        )
        if raw.IsNull(h) { fail record.Failed(code: LastError(), op: "CreateIoCompletionPort") }
        port := Handle(value: raw.Addr(h))
        onerr port.Close()
        var link := windows.JobobjectAssociateCompletionPort(
            completion_key: Address(Cast[uint](KeyJob)),
            completion_port: h,
        )
        if windows.SetInformationJobObject(
            Address(job),
            windows.JobObjectAssociateCompletionPortInformation,
            raw.PtrCast[windows.JobobjectAssociateCompletionPort, void](raw.OfMut(mut link)),
            Cast[u32](SizeOf[windows.JobobjectAssociateCompletionPort]()),
        ) == 0 {
            fail record.Failed(code: LastError(), op: "SetInformationJobObject")
        }
        return port
    }
}

// EnvironmentBlock joins the entries as CreateProcess reads them: each
// terminated, then an empty one.
EnvironmentBlock(a: &Arena, entries: []str): OutOfMemory![]u16 from a {
    var block := List[u16].New(a)
    for entry in entries {
        try block.Extend(try Wide(a, entry))
    }
    if entries.Len() == 0 {
        try block.Push(0)
    }
    try block.Push(0)
    return block.Done()[..]
}

// Sids is a SID_AND_ATTRIBUTES list parsed from text. Close frees each SID.
struct Sids {
    entries: mut []windows.SidAndAttributes
    held: int
}

Sids.Close(self) {
    for i in 0..self.held {
        unsafe "advapi32 allocated each held SID with LocalAlloc; each is freed once" {
            _ = windows.LocalFree(self.entries[i].sid)
        }
    }
}

ParseSids(a: &Arena, io: Io, texts: []str): record.Error!Sids from a {
    advapi := try SystemLibrary(io, "advapi32.dll")
    defer advapi.Close(io)
    entry := Function(&advapi, "ConvertStringSidToSidW") else {
        fail record.Failed(code: ErrorProcNotFound, op: "ConvertStringSidToSidW")
    }
    var sids := Sids(entries: try a.Slice[windows.SidAndAttributes](texts.Len()), held: 0)
    onerr sids.Close()
    for i, one in texts {
        wide := try Wide(a, one)
        unsafe "BOOL(LPCWSTR, PSID*); wide is terminated and the entry takes the SID" {
            parse := raw.FnFromAddr[fn(*u16, **void): i32](entry)
            if parse(raw.Data(wide), raw.OfMut(mut sids.entries[i].sid)) == 0 {
                fail record.Failed(code: LastError(), op: "ConvertStringSidToSidW")
            }
        }
        sids.entries[i].attributes = Cast[u32](windows.SeGroupEnabled)
        sids.held += 1
    }
    return sids
}

/// Creates the child suspended, in its container and job. It has not run
/// when this returns: compare its Confinement with what was asked, then call
/// Supervise, or Close to end it unrun.
export Launch(a: &Arena, io: Io, request: &record.Request): record.Error!Child {
    exe := try Wide(a, request.exe)
    dir := try Wide(a, request.dir)
    command_line := try Wide(a, request.command_line)
    // CreateProcess may write to the command line, so it gets its own copy.
    own_line := try a.Slice[u16](command_line.Len())
    own_line.CopyFrom(command_line)
    environment := try EnvironmentBlock(a, request.environment)

    container := try ParseSids(a, io, &[request.container])
    defer container.Close()
    var capabilities := try ParseSids(a, io, request.capabilities)
    defer capabilities.Close()

    port := try MakePort(request.job)
    onerr port.Close()
    input := try MakePipe(a, port.value, KeyInput, true)
    onerr CloseRaw(input.ours)
    defer CloseRaw(input.theirs)
    output := try MakePipe(a, port.value, KeyOutput, false)
    onerr CloseRaw(output.ours)
    defer CloseRaw(output.theirs)
    errors := try MakePipe(a, port.value, KeyErrors, false)
    onerr CloseRaw(errors.ours)
    defer CloseRaw(errors.theirs)

    inherited := try a.Slice[uint](MaxStreams + request.handles.Len())
    inherited[0] = input.theirs
    inherited[1] = output.theirs
    inherited[2] = errors.theirs
    (mut inherited[MaxStreams..]).CopyFrom(request.handles)
    var jobs: [1]uint = [request.job]
    var no_child := Cast[u32](windows.ProcessCreationChildProcessRestricted)
    var mitigation := Cast[u64](
        windows.ProcessCreationMitigationPolicyWin32kSystemCallDisableAlwaysOn,
    )
    unsafe "kernel32; every attribute value and buffer lives in this frame or in a until the call returns" {
        var security := windows.SecurityCapabilities(
            app_container_sid: container.entries[0].sid,
            // A pointer to an empty list is an invalid parameter.
            capabilities: if capabilities.held == 0 {
                raw.Null[windows.SidAndAttributes]()
            } else {
                raw.DataMut(mut capabilities.entries[..])
            },
            capability_count: Cast[u32](capabilities.held),
            ..zero
        )
        list := try AttributeList(a)
        defer windows.DeleteProcThreadAttributeList(list)
        try {
            Attribute(
                list,
                windows.ProcThreadAttributeHandleListConst,
                raw.PtrCast[uint, void](raw.Data(inherited[..])),
                inherited.Len() * SizeOf[uint](),
            )
            Attribute(
                list,
                windows.ProcThreadAttributeJobListConst,
                raw.PtrCast[uint, void](raw.Data(&jobs)),
                SizeOf[uint](),
            )
            Attribute(
                list,
                windows.ProcThreadAttributeSecurityCapabilitiesConst,
                raw.PtrCast[windows.SecurityCapabilities, void](raw.OfMut(mut security)),
                SizeOf[windows.SecurityCapabilities](),
            )
        }
        if request.deny_children {
            try Attribute(
                list,
                windows.ProcThreadAttributeChildProcessPolicyConst,
                raw.PtrCast[u32, void](raw.OfMut(mut no_child)),
                SizeOf[u32](),
            )
        }
        if request.deny_win32k {
            try Attribute(
                list,
                windows.ProcThreadAttributeMitigationPolicyConst,
                raw.PtrCast[u64, void](raw.OfMut(mut mitigation)),
                SizeOf[u64](),
            )
        }
        var startup := Zero[windows.Startupinfoexw]()
        startup.startup_info.cb = Cast[u32](SizeOf[windows.Startupinfoexw]())
        startup.startup_info.dw_flags = Cast[u32](windows.StartfUsestdhandles)
        startup.startup_info.h_std_input = Address(input.theirs)
        startup.startup_info.h_std_output = Address(output.theirs)
        startup.startup_info.h_std_error = Address(errors.theirs)
        startup.lp_attribute_list = list
        // Detached: a console, even a hidden one, is a second process in the job.
        flags := Cast[u32](windows.ExtendedStartupinfoPresent | windows.CreateSuspended |
            windows.CreateUnicodeEnvironment | windows.DetachedProcess)
        // The first start of a program can take seconds while it is scanned.
        made := runtime.Blocking(
            io.NoCancel(),
            Creation(
                token: request.token,
                exe: raw.Addr(raw.Data(exe)),
                line: raw.Addr(raw.DataMut(own_line)),
                environment: raw.Addr(raw.Data(environment)),
                dir: raw.Addr(raw.Data(dir)),
                startup: raw.Addr(raw.OfMut(mut startup)),
                flags,
                ..zero
            ),
            Create,
        ) else { Creation(code: ErrorOperationAborted, ..zero) }
        if made.process == 0 { fail record.Failed(code: made.code, op: "CreateProcessAsUserW") }
        return Child(
            process: made.process,
            thread: made.thread,
            port: port.Take(),
            job: request.job,
            input: input.ours,
            output: output.ours,
            errors: errors.ours,
            pid: made.pid,
        )
    }
}

// AttributeList makes an empty list with room for MaxAttributes in a.
AttributeList(a: &Arena): record.Error!*windows.ProcThreadAttributeList {
    var size: u64 = 0
    unsafe "kernel32; the first call only reports the size, the second fills that many bytes" {
        _ = windows.InitializeProcThreadAttributeList(
            raw.Null[windows.ProcThreadAttributeList](),
            MaxAttributes,
            0,
            raw.OfMut(mut size),
        )
        storage := try a.Slice[u64](Cast[int]((size + 7) / 8))
        list := raw.PtrCast[u64, windows.ProcThreadAttributeList](raw.DataMut(storage))
        if windows.InitializeProcThreadAttributeList(
            list,
            MaxAttributes,
            0,
            raw.OfMut(mut size),
        ) == 0 {
            fail record.Failed(code: LastError(), op: "InitializeProcThreadAttributeList")
        }
        return list
    }
}

Attribute(
    list: *windows.ProcThreadAttributeList,
    number: i32,
    value: *void,
    bytes: int,
): record.Failed!void {
    unsafe "kernel32; the caller keeps list and value alive until process creation" {
        if windows.UpdateProcThreadAttribute(
            list,
            0,
            Cast[u64](number),
            value,
            Cast[u64](bytes),
            raw.Null[void](),
            raw.Null[u64](),
        ) == 0 {
            fail record.Failed(code: LastError(), op: "UpdateProcThreadAttribute")
        }
    }
}

/// Ends the child if it still runs and releases its handles. The job stays
/// with its owner.
export Child.Close(self) {
    Child(process, thread, port, input, output, errors, ..) := self
    unsafe "kernel32; a child that ended already makes this call fail harmlessly" {
        _ = windows.TerminateProcess(Address(process), KilledExitCode)
    }
    for h in [input, output, errors, thread, process, port] {
        CloseRaw(h)
    }
}
