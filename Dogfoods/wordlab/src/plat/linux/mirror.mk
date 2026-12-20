// Why: a second reader needs its own descriptor to the sealed page.
// What: check the seal and compare the file header with the published
// header before mapping the record a second time.
// How: all descriptor operations concern this process's live memory file.
// The original descriptor and its current file offset stay untouched.

import std.linux
import std.raw
import std.runtime
import std.vm

const GetSeals: uint = 1034
const SealShrink: uint = 2
const DupCloexec: uint = 1030

export Mirror(
    sys: &System,
    backend: str,
    region: &vm.SharedRegion,
): vm.Error|Canceled!vm.SharedRegion {
    if backend != "mirror" { fail vm.Unsupported }
    io := sys.io
    // Identify the publishing thread before the wait, which can migrate.
    sender := runtime.ThreadId()
    notified := Published(io) else e {
        match e {
            Canceled { fail Canceled }
            runtime.Unsupported { fail vm.Unsupported }
            runtime.OsError(code) { fail vm.Os(code) }
            _ { fail vm.Unsupported }
        }
    }
    if notified != sender { fail vm.Misaligned }
    fd := region.Handle()
    unsafe "fd is a live memfd, header has eight writable bytes, and only our duplicate is closed on failed adoption" {
        flags := linux.Syscall2(linux.Nrs.fcntl, fd, GetSeals)
        if flags.errno != 0 || (flags.r & SealShrink) == 0 {
            fail vm.Unsupported
        }
        var header: [8]u8 = [0; 8]
        read := linux.Syscall4(linux.Nrs.pread64, fd, raw.Addr(raw.OfMut(mut header[0])), 8, 0)
        if read.errno != 0 {
            fail vm.Os(code: Cast[i64](read.errno))
        }
        if read.r != 8 || header[0] != b'M' || header[1] != b'K' || header[2] != 1 {
            fail vm.Misaligned
        }
        duplicate := linux.Syscall3(linux.Nrs.fcntl, fd, DupCloexec, 3)
        if duplicate.errno != 0 {
            fail vm.Os(code: Cast[i64](duplicate.errno))
        }
        result := vm.SharedRegion.FromHandle(duplicate.r) else e {
            _ = linux.Syscall1(linux.Nrs.close, duplicate.r)
            fail e
        }
        return result
    }
}

const CloexecNonblock: uint = 0x80000 | 0x800
const Interrupted: int = 4

// Linux pollfd and a zero timeout keep the post-read check nonblocking.
struct PollFd {
    fd: i32
    events: i16
    returned: i16
}

// Publish the completed page with one eventfd notification. Its payload
// is the producer's thread id. Readiness must leave that payload intact,
// and a single read must drain the notification completely.
Published(io: Io): Canceled|runtime.Error!u64 {
    unsafe "eventfd is private, nonblocking and live across the wait. The read targets an eight-byte word. ppoll receives one pollfd and two zero time words, without a signal mask" {
        tid := linux.Syscall0(linux.Nrs.gettid)
        if tid.errno != 0 { fail runtime.OsError(code: i64(tid.errno)) }
        if tid.r == 0 || tid.r > 0xffffffff { fail runtime.Unsupported }
        fd := linux.Syscall2(linux.Nrs.eventfd2, tid.r, CloexecNonblock)
        if fd.errno != 0 { fail runtime.OsError(code: i64(fd.errno)) }
        defer CloseEvent(fd.r)
        events := try runtime.Ready(io, fd.r, runtime.ReadyRead)
        if (events & runtime.ReadyRead) == 0 { fail runtime.Unsupported }
        var who: u64 = 0
        for {
            n := linux.Syscall(linux.Nrs.read, fd.r, raw.Addr(raw.OfMut(mut who)), 8, 0, 0, 0)
            if n.errno == Interrupted { continue }
            if n.errno != 0 { fail runtime.OsError(code: i64(n.errno)) }
            if n.r != 8 { fail runtime.Unsupported }
            break
        }
        var poll := PollFd(fd: Cast[i32](fd.r), events: 1, returned: 0)
        var timeout: [2]i64 = [0; 2]
        for {
            state := linux.Syscall5(
                linux.Nrs.ppoll, raw.Addr(raw.OfMut(mut poll)), 1,
                raw.Addr(raw.OfMut(mut timeout[0])), 0, 0,
            )
            if state.errno == Interrupted { continue }
            if state.errno != 0 { fail runtime.OsError(code: i64(state.errno)) }
            if state.r != 0 || poll.returned != 0 { fail runtime.Unsupported }
            return who
        }
    }
}

CloseEvent(fd: uint) {
    unsafe "Published owns this eventfd, and close must not be retried" {
        _ = linux.Syscall1(linux.Nrs.close, fd)
    }
}
