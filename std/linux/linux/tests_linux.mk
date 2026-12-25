// Why: the raw system call must hand back the kernel's result and errno
// unchanged across both x86_64-linux and aarch64-linux.
// What: tests of Syscall, Syscall0..Syscall5, NrX64, NrA64 and Nrs.
// How: run on Linux (`mk test --std=std.linux --target=x86_64-linux` or
// `--target=aarch64-linux`).

test "Linux Syscall getpid is positive with errno 0" {
    v := Syscall0(Nrs.getpid)
    Assert(v.errno == 0)
    Assert(v.r > 0 && v.r < 1 << 22)
}

test "Linux Syscall close of a bad fd is EBADF" {
    v := Syscall1(Nrs.close, 0xFFFF_FFFF)
    Assert(v.errno == 9)
    Assert(v.r == 0xFFFF_FFFF_FFFF_FFF7)
}

test "Linux Syscall of an unknown number is ENOSYS" {
    v := Syscall(100000, 0, 0, 0, 0, 0, 0)
    Assert(v.errno == 38)
}

test "Linux Nrs matches active target architecture table" {
    Assert(NrX64.getpid == 39)
    Assert(NrA64.getpid == 172)
    Assert(NrX64.write == 1)
    Assert(NrA64.write == 64)
    Assert(NrX64.memfd_create == 319)
    Assert(NrA64.memfd_create == 279)
    if Target.arch == .Arm64 {
        Assert(Nrs.getpid == 172 && Nrs.close == 57)
    } else {
        Assert(Nrs.getpid == 39 && Nrs.close == 3)
    }
}

test "Linux Syscall arity wrappers forward arguments cleanly" {
    p := Syscall0(Nrs.getpid)
    Assert(p.errno == 0 && p.r > 0)
    b := Syscall1(Nrs.close, 0xFFFF_FFFF)
    Assert(b.errno == 9)
    w2 := Syscall2(Nrs.kill, p.r, 0)
    Assert(w2.errno == 0)
    w3 := Syscall3(Nrs.fcntl, 0xFFFF_FFFF, 3, 0)
    Assert(w3.errno == 9)
}
