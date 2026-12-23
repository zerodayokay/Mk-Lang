// Why: a closed directory keeps others from the files in it only as long as
// no file has a second name somewhere else.
// What: test blocks of std.sys on Linux: what OthersAt and EntryAt answer for open
// and closed files and directories, with one name and with two.
// How: a private directory of this process in /tmp, filled by system calls,
// since std.fs makes no hard links. Run by `mk test --std=std.sys --target
// x86_64-linux`.

import std.core
import std.raw

// PvPath writes the path of tail in this process's directory, with a NUL
// behind it, into out and returns its length.
PvPath(out: mut [96]u8, tail: str): int {
    var n := 0
    for x in "/tmp/mk-private-".AsBytes() {
        out[n] = x
        n += 1
    }
    var v := Syscall(Nrs().getpid, 0, 0, 0, 0, 0, 0)
    for v > 0 {
        out[n] = 48 + Trunc[u8](v % 10)
        n += 1
        v /= 10
    }
    for x in tail.AsBytes() {
        out[n] = x
        n += 1
    }
    out[n] = 0
    return n
}

// PvDo is the system call nr on the path of tail with the arguments b and c
// behind it. It must succeed.
PvDo(nr: uint, tail: str, b: uint, c: uint): uint {
    var p: [96]u8 = [0; 96]
    _ = PvPath(mut p, tail)
    unsafe "system call; p is NUL-terminated" {
        r := Syscall(nr, AtFdcwd, raw.Addr(raw.Data(&p)), b, c, 0, 0)
        Assert(!IsErr(r))
        return Trunc[uint](r)
    }
}

PvOthers(tail: str, above: bool): i64 {
    var p: [96]u8 = [0; 96]
    n := PvPath(mut p, tail)
    r := OthersAt(p[0..n], above)
    Assert(r.err == core.SysErr.None)
    return r.value
}

// PvNames is how many names EntryAt counts for name in this process's directory.
PvNames(name: str): i64 {
    dir := PvDo(Nrs().openat, "", OPath | OCloExec, 0)
    var w := core.IoWords(a: 0, b: 0, c: 0, d: 0)
    r := EntryAt(dir, name.AsBytes(), name.AsBytes(), mut w)
    _ = Close(dir)
    Assert(r.err == core.SysErr.None)
    return w.d
}

test "Private-Links an open file with a second name is within reach from elsewhere" {
    var p: [96]u8 = [0; 96]
    n := PvPath(mut p, "")
    Assert(MakePrivateDir(p[0..n]).err == core.SysErr.None)
    Assert(PvOthers("", false) == 0 && PvOthers("", true) == core.IoOthersOut)
    // O_CREAT.
    h := PvDo(Nrs().openat, "/a", 0o100 | OCloExec, 0o600)
    unsafe "h is closed once" {
        _ = Syscall(Nrs().close, h, 0, 0, 0, 0, 0)
    }
    Assert(PvOthers("/a", false) == 0)
    _ = PvDo(Nrs().fchmodat, "/a", 0o644, 0)
    Assert(PvOthers("/a", false) == core.IoOthersIn && PvNames("a") == 1)
    var q: [96]u8 = [0; 96]
    _ = PvPath(mut p, "/a")
    _ = PvPath(mut q, "/b")
    unsafe "system call; p and q are NUL-terminated" {
        Assert(Syscall(
            Nrs().linkat,
            AtFdcwd,
            raw.Addr(raw.Data(&p)),
            AtFdcwd,
            raw.Addr(raw.Data(&q)),
            0,
            0,
        ) == 0)
    }
    Assert(PvOthers("/a", false) == (core.IoOthersIn | core.IoOthersUnknown))
    Assert(PvNames("a") == 2 && PvNames("b") == 2)
    // Closed under one name is closed under both.
    _ = PvDo(Nrs().fchmodat, "/b", 0o600, 0)
    Assert(PvOthers("/a", false) == 0)
    // A directory counts a link for each one in it, and has no second name.
    for d in ["/d", "/d/e"] {
        _ = PvDo(Nrs().mkdirat, d, 0o755, 0)
    }
    _ = PvDo(Nrs().fchmodat, "/d", 0o755, 0)
    Assert(PvOthers("/d", false) == core.IoOthersIn && PvNames("d") == 1)
    for f in ["/a", "/b"] {
        _ = PvDo(Nrs().unlinkat, f, 0, 0)
    }
    for d in ["/d/e", "/d", ""] {
        _ = PvDo(Nrs().unlinkat, d, AtRemoveDir, 0)
    }
}
