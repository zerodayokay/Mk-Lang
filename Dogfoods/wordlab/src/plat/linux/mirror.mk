// Why: a second reader needs its own descriptor to the sealed page.
// What: check the seal and compare the file header with the published
// header before mapping the record a second time.
// How: all descriptor operations concern this process's live memory file.
// The original descriptor and its current file offset stay untouched.

import std.linux
import std.raw
import std.vm

const GetSeals: uint = 1034
const SealShrink: uint = 2
const DupCloexec: uint = 1030

export Mirror(region: &vm.SharedRegion): vm.Error!vm.SharedRegion {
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
