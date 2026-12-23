// Why: std refuses or retries for its own reasons, which would hide what
// Windows itself answers to a confined program.
// What: one function per attempt, each the plain system call, and the few
// objects of the parent that std does not make.
// How: an attempt returns 0 or the Windows error code. What it made or
// opened is given back at once or ends with this short-lived process.

import c.windows
import std.raw
import std.runtime
import std.text

const ShareAll: u32 = 7
const BackupSemantics: u32 = 0x0200_0000
const Invalid: uint = 0xFFFF_FFFF_FFFF_FFFF
const NoSocket: u64 = 0xFFFF_FFFF_FFFF_FFFF
const ProcessVmRead: u32 = 0x10
const ProcessTerminate: u32 = 1

// SYNCHRONIZE, PROCESS_QUERY_LIMITED_INFORMATION and PROCESS_TERMINATE.
const WatchRights: u32 = 0x0010_1001
const CommitReserve: u32 = 0x3000
const Winsock22: u16 = 0x0202
const Internet: i32 = 2
const LoopbackBytes: i32 = 16
const SectionBytes: u32 = 4096
const PipeInstances: u32 = 2

const Read: u32 = 0x8000_0000
const Write: u32 = 0x4000_0000
const CreateNew: u32 = 1
const OpenExisting: u32 = 3
const Stream: i32 = 1
const Packets: i32 = 2

LastError(): u32 {
    unsafe "kernel32; reads this thread's error slot" {
        return windows.GetLastError()
    }
}

Wide(a: &Arena, s: str): OutOfMemory![]u16 from a {
    units := try text.ToUtf16(a, s)
    out := try a.Slice[u16](units.Len() + 1)
    (mut out[0..units.Len()]).CopyFrom(units)
    out[units.Len()] = 0
    return out[..]
}

// OpenPath opens a file or directory with these rights and closes it.
OpenPath(a: &Arena, path: str, rights: u32, how: u32): OutOfMemory!u32 {
    wide := try Wide(a, path)
    unsafe "kernel32; wide is terminated and an opened handle is closed at once" {
        h := windows.CreateFileW(
            raw.Data(wide),
            rights,
            ShareAll,
            raw.Null[windows.SecurityAttributes](),
            how,
            BackupSemantics,
            raw.Null[void](),
        )
        if raw.Addr(h) == Invalid {
            return windows.GetLastError()
        }
        _ = windows.CloseHandle(h)
    }
    return 0
}

// FillMapped gives the file at path a length of bytes and writes all of it
// through a view, never with a write call.
FillMapped(a: &Arena, path: str, bytes: int): OutOfMemory!u32 {
    wide := try Wide(a, path)
    unsafe "kernel32; wide is terminated, the view is bytes long, and all of it is given back" {
        file := windows.CreateFileW(
            raw.Data(wide),
            Read | Write,
            ShareAll,
            raw.Null[windows.SecurityAttributes](),
            CreateNew,
            0,
            raw.Null[void](),
        )
        if raw.Addr(file) == Invalid {
            return windows.GetLastError()
        }
        defer { _ = windows.CloseHandle(file) }
        section := windows.CreateFileMappingW(
            file,
            raw.Null[windows.SecurityAttributes](),
            Cast[u32](windows.PageReadwrite),
            0,
            Cast[u32](bytes),
            raw.Null[u16](),
        )
        if raw.IsNull(section) {
            return windows.GetLastError()
        }
        defer { _ = windows.CloseHandle(section) }
        mapped := windows.MapViewOfFile(section, Cast[u32](windows.FileMapWrite), 0, 0, 0)
        if raw.IsNull(mapped) {
            return windows.GetLastError()
        }
        (mut raw.SliceMut(raw.PtrCast[void, u8](mapped), bytes)[..]).Fill(b'x')
        _ = windows.UnmapViewOfFile(mapped)
    }
    return 0
}

ListDirectory(a: &Arena, dir: str): OutOfMemory!u32 {
    wide := try Wide(a, try a.Fmt("{dir}\\*", (dir)))
    var entry := Zero[windows.Win32FindDataw]()
    unsafe "kernel32; entry is a live record and a found handle is closed at once" {
        h := windows.FindFirstFileW(raw.Data(wide), raw.OfMut(mut entry))
        if raw.Addr(h) == Invalid {
            return windows.GetLastError()
        }
        _ = windows.FindClose(h)
    }
    return 0
}

DeletePath(a: &Arena, path: str): OutOfMemory!u32 {
    wide := try Wide(a, path)
    unsafe "kernel32; wide is terminated" {
        return if windows.DeleteFileW(raw.Data(wide)) == 0 { windows.GetLastError() } else { 0 }
    }
}

// RemoveEmpty removes an empty directory, or a link and not its target.
RemoveEmpty(a: &Arena, path: str): OutOfMemory!bool {
    wide := try Wide(a, path)
    unsafe "kernel32; wide is terminated" {
        return windows.RemoveDirectoryW(raw.Data(wide)) != 0
    }
}

// MoveAndBack renames path and, when that worked, undoes it.
MoveAndBack(a: &Arena, path: str): OutOfMemory!u32 {
    from_name := try Wide(a, path)
    to_name := try Wide(a, try a.Fmt("{path}.moved", (path)))
    unsafe "kernel32; both names are terminated" {
        if windows.MoveFileW(raw.Data(from_name), raw.Data(to_name)) == 0 {
            return windows.GetLastError()
        }
        _ = windows.MoveFileW(raw.Data(to_name), raw.Data(from_name))
    }
    return 0
}

OpenUserKey(a: &Arena, name: str, rights: i32): OutOfMemory!u32 {
    wide := try Wide(a, name)
    var key := raw.Null[windows.HkeyStruct]()
    unsafe "advapi32; wide is terminated and an opened key is closed at once" {
        user := raw.FromAddr[windows.HkeyStruct](windows.HkeyCurrentUser)
        code := windows.RegOpenKeyExW(
            user,
            raw.Data(wide),
            0,
            Cast[u32](rights),
            raw.OfMut(mut key),
        )
        if code == 0 {
            _ = windows.RegCloseKey(key)
        }
        return Cast[u32](code)
    }
}

// MakeUserKey creates a key of the user and deletes it.
MakeUserKey(a: &Arena, name: str): OutOfMemory!u32 {
    wide := try Wide(a, name)
    var key := raw.Null[windows.HkeyStruct]()
    unsafe "advapi32; wide is terminated and a created key is closed and deleted at once" {
        user := raw.FromAddr[windows.HkeyStruct](windows.HkeyCurrentUser)
        code := windows.RegCreateKeyExW(
            user,
            raw.Data(wide),
            0,
            raw.Null[u16](),
            0,
            Cast[u32](windows.KeyWrite),
            raw.Null[windows.SecurityAttributes](),
            raw.OfMut(mut key),
            raw.Null[u32](),
        )
        if code == 0 {
            _ = windows.RegCloseKey(key)
            _ = windows.RegDeleteKeyW(user, raw.Data(wide))
        }
        return Cast[u32](code)
    }
}

OpenProcessFor(pid: u32, rights: u32): u32 {
    unsafe "kernel32; an opened handle is closed at once" {
        h := windows.OpenProcess(rights, 0, pid)
        if raw.IsNull(h) {
            return windows.GetLastError()
        }
        _ = windows.CloseHandle(h)
    }
    return 0
}

// Start runs exe with this command line and no list of handles, so it gets
// every inheritable handle of this process. It is the running process, or 0
// and the error.
Start(a: &Arena, exe: str, line: str): OutOfMemory!(process: uint, code: u32) {
    path := try Wide(a, exe)
    text_line := try Wide(a, line)
    own_line := try a.Slice[u16](text_line.Len())
    own_line.CopyFrom(text_line)
    var startup := Zero[windows.Startupinfow]()
    startup.cb = Cast[u32](SizeOf[windows.Startupinfow]())
    var made := Zero[windows.ProcessInformation]()
    unsafe "kernel32; the records and both strings live until the call returns" {
        if windows.CreateProcessW(
            raw.Data(path),
            raw.DataMut(own_line),
            raw.Null[windows.SecurityAttributes](),
            raw.Null[windows.SecurityAttributes](),
            1,
            Cast[u32](windows.CreateNoWindow),
            raw.Null[void](),
            raw.Null[u16](),
            raw.OfMut(mut startup),
            raw.OfMut(mut made),
        ) == 0 {
            return (process: 0, code: windows.GetLastError())
        }
        _ = windows.CloseHandle(made.h_thread)
        return (process: raw.Addr(made.h_process), code: 0)
    }
}

// Ended waits at most ms for process, closes it and returns its exit code.
// A process that still runs then gives none, and is ended if it may be.
Ended(process: uint, ms: u32): ?u32 {
    var code: u32 = 0
    unsafe "kernel32; the caller hands over an open process handle" {
        h := raw.FromAddr[void](process)
        done := windows.WaitForSingleObject(h, ms) == 0
        _ = windows.GetExitCodeProcess(h, raw.OfMut(mut code))
        _ = windows.TerminateProcess(h, 1)
        _ = windows.CloseHandle(h)
        return if done { some(code) } else { none }
    }
}

// UsedNs is the user and kernel time that Windows charged this process so far.
UsedNs(): i64 {
    var times: [4]windows.Filetime = [Zero[windows.Filetime](); 4]
    unsafe "kernel32; the four records live until the call returns" {
        _ = windows.GetProcessTimes(
            windows.GetCurrentProcess(),
            raw.OfMut(mut times[0]),
            raw.OfMut(mut times[1]),
            raw.OfMut(mut times[2]),
            raw.OfMut(mut times[3]),
        )
    }
    return (Units(&times[2]) + Units(&times[3])) * 100
}

// HideMs is how long a program that hides works by the clock before it gives up.
const HideMs: i64 = 5_000
const TickNs: i64 = 15_625_000
const EarlyNs: i64 = 1_000_000

// Hide works without being charged for it. It stays on one processor, learns
// from its own time when the system clock ticks, and pauses across each tick.
Hide(): u32 {
    unsafe "kernel32; due outlives each call, and the timer ends with this process" {
        here := windows.GetCurrentProcessorNumber()
        if here > 63 || windows.SetThreadAffinityMask(windows.GetCurrentThread(), 1 << here) == 0 {
            return 1
        }
        timer := windows.CreateWaitableTimerExW(
            raw.Null[windows.SecurityAttributes](),
            raw.Null[u16](),
            Cast[u32](windows.CreateWaitableTimerHighResolution),
            Cast[u32](windows.TimerAllAccess),
        )
        if raw.IsNull(timer) {
            return windows.GetLastError()
        }
        start := ClockNs()
        var tick := NextCharge()
        var charged := UsedNs()
        for ClockNs() - start < HideMs * 1_000_000 {
            if UsedNs() != charged {
                tick = NextCharge()
                charged = UsedNs()
            }
            next := tick + ((ClockNs() - tick) / TickNs + 1) * TickNs
            for ClockNs() < next - EarlyNs {}
            var due := Zero[windows.LargeInteger]()
            due.SetQuadPart(-2 * EarlyNs / 100)
            _ = windows.SetWaitableTimer(timer, raw.Of(&due), 0, none, raw.Null[void](), 0)
            _ = windows.WaitForSingleObject(timer, 1000)
        }
    }
    return 0
}

// NextCharge works until this process is charged and says when that was.
NextCharge(): i64 {
    before := UsedNs()
    for UsedNs() == before {}
    return ClockNs()
}

ClockNs(): i64 {
    return Trunc[i64](runtime.MonotonicNanos())
}

// HasSteadyCounter is whether the processor states that its time stamp counter
// keeps one rate: bit 8 of edx in leaf 0x80000007.
HasSteadyCounter(): bool {
    return Cpuid(0x8000_0000).a >= 0x8000_0007 && Cpuid(0x8000_0007).d & 0x100 != 0
}

// Cpuid writes rbx, which asm may not name, so the template keeps it in t.
Cpuid(leaf: u32): (a: u32, d: u32) {
    var a := leaf
    var b: u32 = 0
    var c: u32 = 0
    var d: u32 = 0
    unsafe "cpuid writes only eax to edx, and rbx is kept in t around it" {
        asm("mov {t:r}, rbx\ncpuid\nxchg {t:r}, rbx", t: out(reg) b, inout("eax") a, inout("ecx") c, out("edx") d, options(nomem, nostack, preserves_flags))
    }
    return (a, d)
}

Units(t: &windows.Filetime): i64 {
    return i64(t.dw_high_date_time) << 32 | i64(t.dw_low_date_time)
}

// Watch opens a running process so that its end can be waited for.
Watch(pid: u32): uint {
    unsafe "kernel32; the caller gives the handle to Ended" {
        return raw.Addr(windows.OpenProcess(WatchRights, 0, pid))
    }
}

SendTo(kind: i32, port: u16): u32 {
    var data := Zero[windows.WsaData]()
    var to := Zero[windows.Sockaddr]()
    to.sa_family = Cast[u16](Internet)
    to.sa_data[0] = Trunc[u8](port >> 8)
    to.sa_data[1] = Trunc[u8](port)
    to.sa_data[2] = 127
    to.sa_data[5] = 1
    byte: [1]u8 = [b'x']
    unsafe "ws2_32; data, to and byte are live, and the socket is closed at once" {
        code := windows.WSAStartup(Winsock22, raw.OfMut(mut data))
        if code != 0 {
            return Cast[u32](code)
        }
        s := windows.socket(Internet, kind, 0)
        if u64(s) == NoSocket {
            return Cast[u32](windows.WSAGetLastError())
        }
        defer { _ = windows.closesocket(s) }
        if kind == Packets {
            sent := windows.sendto(s, raw.Data(&byte), 1, 0, raw.Of(&to), LoopbackBytes)
            return if sent == 1 { 0 } else { Cast[u32](windows.WSAGetLastError()) }
        }
        // Windows drops a refused connection in silence and tries for 20 s.
        var later: u32 = 1
        _ = windows.ioctlsocket(s, Trunc[i32](windows.Fionbio), raw.OfMut(mut later))
        _ = windows.connect(s, raw.Of(&to), LoopbackBytes)
        var ready := Zero[windows.FdSet]()
        ready.fd_count = 1
        ready.fd_array[0] = s
        wait := windows.Timeval(tv_sec: 2, tv_usec: 0)
        none_set := raw.Null[windows.FdSet]()
        n := windows.select(0, none_set, raw.OfMut(mut ready), none_set, raw.Of(&wait))
        return if n == 1 { 0 } else { Cast[u32](windows.Wsaetimedout) }
    }
}

// MakePipe serves a pipe that anyone may connect to whom its default access
// list admits, once for each instance.
MakePipe(a: &Arena, name: str, instances: int): OutOfMemory!u32 {
    wide := try Wide(a, name)
    for _ in 0..instances {
        unsafe "kernel32; wide is terminated and the instance ends with this process" {
            h := windows.CreateNamedPipeW(
                raw.Data(wide),
                Cast[u32](windows.PipeAccessDuplex),
                0,
                PipeInstances,
                0,
                0,
                0,
                raw.Null[windows.SecurityAttributes](),
            )
            if raw.Addr(h) == Invalid {
                return windows.GetLastError()
            }
        }
    }
    return 0
}

MakeSection(a: &Arena, name: str): OutOfMemory!u32 {
    wide := try Wide(a, name)
    unsafe "kernel32; wide is terminated and the section ends with this process" {
        h := windows.CreateFileMappingW(
            raw.FromAddr[void](Invalid),
            raw.Null[windows.SecurityAttributes](),
            Cast[u32](windows.PageReadwrite),
            0,
            SectionBytes,
            raw.Data(wide),
        )
        return if raw.IsNull(h) { windows.GetLastError() } else { 0 }
    }
}

OpenSection(a: &Arena, name: str): OutOfMemory!u32 {
    wide := try Wide(a, name)
    unsafe "kernel32; wide is terminated and an opened section is closed at once" {
        h := windows.OpenFileMappingW(Cast[u32](windows.FileMapRead), 0, raw.Data(wide))
        if raw.IsNull(h) {
            return windows.GetLastError()
        }
        _ = windows.CloseHandle(h)
    }
    return 0
}

Session(): u32 {
    var id: u32 = 0
    unsafe "kernel32; id is live" {
        _ = windows.ProcessIdToSessionId(windows.GetCurrentProcessId(), raw.OfMut(mut id))
    }
    return id
}

Pid(): u32 {
    unsafe "kernel32; takes no argument" {
        return windows.GetCurrentProcessId()
    }
}

PidOf(process: uint): u32 {
    unsafe "kernel32; reads the id behind an open process handle" {
        return windows.GetProcessId(raw.FromAddr[void](process))
    }
}

// InheritableFile opens path so that a started process inherits the handle.
InheritableFile(a: &Arena, path: str): OutOfMemory!uint {
    wide := try Wide(a, path)
    var inherits := windows.SecurityAttributes(
        n_length: Cast[u32](SizeOf[windows.SecurityAttributes]()),
        b_inherit_handle: 1,
        ..zero
    )
    unsafe "kernel32; the handle ends with this process" {
        return raw.Addr(windows.CreateFileW(
            raw.Data(wide),
            Read,
            ShareAll,
            raw.OfMut(mut inherits),
            OpenExisting,
            0,
            raw.Null[void](),
        ))
    }
}

// FirstByte reads one byte at the start of the file that handle may name.
FirstByte(handle: uint): ?u8 {
    var byte: u8 = 0
    var got: u32 = 0
    var at := Zero[windows.Overlapped]()
    unsafe "kernel32; Windows checks the handle value and the buffer holds one byte" {
        ok := windows.ReadFile(
            raw.FromAddr[void](handle),
            raw.PtrCast[u8, void](raw.OfMut(mut byte)),
            1,
            raw.OfMut(mut got),
            raw.OfMut(mut at),
        )
        return if ok != 0 && got == 1 { some(byte) } else { none }
    }
}

// Commit takes n blocks of bytes from Windows and returns how many it got.
Commit(n: int, bytes: u64): int {
    for i in 0..n {
        unsafe "kernel32; each block is kept until the process ends" {
            at := windows.VirtualAlloc(
                raw.Null[void](),
                bytes,
                CommitReserve,
                Cast[u32](windows.PageReadwrite),
            )
            if raw.IsNull(at) {
                return i
            }
        }
    }
    return n
}

LoadUser32(a: &Arena): OutOfMemory!u32 {
    wide := try Wide(a, "user32.dll")
    unsafe "kernel32; wide is terminated and the library stays loaded" {
        return if raw.IsNull(windows.LoadLibraryW(raw.Data(wide))) { windows.GetLastError() } else { 0 }
    }
}

// Fault ends this process with an exception that no handler sees.
Fault() {
    unsafe "kernel32; null records ask for a default one, and the call does not return" {
        windows.RaiseFailFastException(
            raw.Null[windows.ExceptionRecord](),
            raw.Null[windows.Context](),
            0,
        )
    }
}

// Quietly keeps a crash of a program started from here from opening the
// error reporter.
Quietly() {
    unsafe "kernel32; sets one word of this process, which children inherit" {
        _ = windows.SetErrorMode(Cast[u32](windows.SemNogpfaulterrorbox))
    }
}
