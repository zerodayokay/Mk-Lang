// Why: rights that only look right in a list are worth nothing. What counts is
// whether another account is refused.
// What: test blocks of std.sys on Windows: MakePrivateDir against a stranger
// beside a plain directory in the same place, what comes from above,
// OthersAt's answer for access lists of every kind, and OwnerIn's for
// descriptors that are not whole.
// How: the stranger is this process's own token with the user and the
// Administrators switched off (CreateRestrictedToken), which the thread takes
// on while it tries: it is let in only where any account of the machine is.
// Directories with chosen rights are made from an SDDL string.

import std.core
import std.raw

extern CreateRestrictedToken(
    token: uint,
    flags: u32,
    disabled: u32,
    disable: *uint,
    deleted: u32,
    delete: *uint,
    restricted: u32,
    restrict: *uint,
    out: *uint,
): i32
extern ImpersonateLoggedOnUser(token: uint): i32
extern RevertToSelf(): i32

const PvOwn: str = "(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)"
// FILE_LIST_DIRECTORY, FILE_ADD_FILE, DELETE, READ_CONTROL and WRITE_DAC.
const PvRights: [5]u32 = [1, 2, 0x1_0000, 0x2_0000, 0x4_0000]

// PvCase is one more entry in a list, and OthersAt's answer for the directory
// itself and for it as one above.
struct PvCase {
    sddl: str
    itself: i64
    above: i64
}

// PvPath joins the directory for temporary files, a name of this process and
// tail into out.
PvPath(out: mut [600]u8, tail: str): int {
    var n := GetEnvRaw(raw.Null[u8](), "TEMP", mut out[..])
    Assert(n > 0 && n < 500)
    for x in "\\mk-private-".AsBytes() {
        out[n] = x
        n += 1
    }
    var v := WinCurrentPid().value
    for v > 0 {
        out[n] = 48 + Trunc[u8](v % 10)
        n += 1
        v /= 10
    }
    for x in tail.AsBytes() {
        out[n] = x
        n += 1
    }
    return n
}

// PvOpen is the system's error for opening the entry at the path of tail with
// access, 0 when it opens.
PvOpen(tail: str, access: u32): u32 {
    var b: [600]u8 = [0; 600]
    n := PvPath(mut b, tail)
    var w: [1024]u16 = [0; 1024]
    Assert(Wide(PathOf(b[0..n]), mut w) > 0)
    unsafe "kernel32; w is NUL-terminated" {
        h := CreateFileW(
            raw.Data(&w),
            access,
            ShareAll,
            raw.Null[u8](),
            OpenExisting,
            FlagBackupSemantics,
            0,
        )
        if h == InvalidHandle {
            return GetLastError()
        }
        _ = CloseHandle(h)
    }
    return 0
}

// PvMake makes a directory with the rights that sddl names, or plainly with
// none.
PvMake(tail: str, sddl: str) {
    var b: [600]u8 = [0; 600]
    n := PvPath(mut b, tail)
    var w: [1024]u16 = [0; 1024]
    Assert(Wide(PathOf(b[0..n]), mut w) > 0)
    var sd: uint = 0
    if sddl.Len() > 0 {
        s := WinPipeSecurity(sddl)
        Assert(s.err == core.SysErr.None)
        sd = Trunc[uint](s.value)
    }
    unsafe "kernel32; w is NUL-terminated and sd lives until it is freed below" {
        var sa: [3]uint = [24, sd, 0]
        Assert(CreateDirectoryW(raw.Data(&w), raw.PtrCast[uint, u8](raw.DataMut(mut sa))) != 0)
    }
    WinFreeSecurity(sd)
}

// PvList makes a directory that the system, the Administrators and more, the
// rest of an SDDL list, have rights to.
PvList(tail: str, more: str) {
    var b: [256]u8 = [0; 256]
    var n := 0
    for part in ["D:P", PvOwn, more] {
        for x in part.AsBytes() {
            b[n] = x
            n += 1
        }
    }
    PvMake(tail, PathOf(b[0..n]))
}

PvPrivate(tail: str): core.SysErr {
    var b: [600]u8 = [0; 600]
    n := PvPath(mut b, tail)
    return MakePrivateDir(b[0..n]).err
}

PvOthers(tail: str, above: bool): i64 {
    var b: [600]u8 = [0; 600]
    n := PvPath(mut b, tail)
    r := OthersAt(b[0..n], above)
    Assert(r.err == core.SysErr.None)
    return r.value
}

// PvRemove deletes the empty directory at the path of tail.
PvRemove(tail: str) {
    var b: [600]u8 = [0; 600]
    n := PvPath(mut b, tail)
    var w: [1024]u16 = [0; 1024]
    Assert(Wide(PathOf(b[0..n]), mut w) > 0)
    unsafe "kernel32; w is NUL-terminated" {
        Assert(RemoveDirectoryW(raw.Data(&w)) != 0)
    }
}

// PvStranger lets the thread be another account until RevertToSelf.
PvStranger() {
    var me: [68]u8 = [0; 68]
    Assert(UserSid(mut me) > 0)
    var token: uint = 0
    var less: uint = 0
    unsafe "advapi32; both SIDs live in this frame until the call returns" {
        // TOKEN_ASSIGN_PRIMARY | TOKEN_DUPLICATE | TOKEN_IMPERSONATE | TOKEN_QUERY.
        Assert(OpenProcessToken(GetCurrentProcess(), 15, raw.OfMut(mut token)) != 0)
        var admins := SidAdmins
        var off: [4]uint = [raw.Addr(raw.Data(&me)), 0, raw.Addr(raw.Data(&admins)), 0]
        no := raw.Null[uint]()
        // DISABLE_MAX_PRIVILEGE.
        Assert(CreateRestrictedToken(
            token,
            1,
            2,
            raw.DataMut(mut off),
            0,
            no,
            0,
            no,
            raw.OfMut(mut less),
        ) != 0)
        Assert(ImpersonateLoggedOnUser(less) != 0)
        _ = CloseHandle(less)
        _ = CloseHandle(token)
    }
}

test "Private-Stranger another account is refused in a private directory and let into a plain one beside it" (sys: &System) {
    // As the root of a data drive has it: every account may change what is
    // made here.
    PvList("", "(A;OICI;0x1301bf;;;AU)")
    PvMake("\\plain", "")
    Assert(PvPrivate("\\closed") == core.SysErr.None)
    Assert(PvPrivate("\\closed") == core.SysErr.Exists)
    PvMake("\\closed\\sub", "")
    PvMake("\\plain\\sub", "")
    var plain: u32 = 0
    var closed: u32 = 0
    PvStranger()
    for right in PvRights {
        plain |= PvOpen("\\plain", right) | PvOpen("\\plain\\sub", right)
        for p in ["\\closed", "\\closed\\sub"] {
            // ERROR_ACCESS_DENIED.
            if PvOpen(p, right) == 5 {
                closed += 1
            }
        }
    }
    unsafe "advapi32; the thread is this process's user again" {
        Assert(RevertToSelf() != 0)
    }
    Assert(closed == 10)
    // AU has no WRITE_DAC there.
    Assert(plain == 5)
    for right in PvRights {
        Assert(PvOpen("\\closed", right) == 0 && PvOpen("\\closed\\sub", right) == 0)
    }
    Assert(PvOthers("\\plain", false) == core.IoOthersIn && PvOthers(
        "\\plain\\sub",
        false,
    ) == core.IoOthersIn)
    Assert(PvOthers("\\closed", false) == 0 && PvOthers("\\closed\\sub", false) == 0)
    // Others may delete the directory above, and rename it, but nothing in
    // the closed one.
    Assert(PvOthers("", true) == core.IoOthersIn && PvOthers("\\closed", true) == 0)
    for p in ["\\closed\\sub", "\\closed", "\\plain\\sub", "\\plain", ""] {
        PvRemove(p)
    }
}

test "Private-Lists OthersAt says In for every list that lets another account in" (sys: &System) {
    for c in [
        PvCase(sddl: "", itself: 0, above: 0),
        // Everyone may look at its times and rights.
        PvCase(sddl: "(A;;0x120080;;;WD)", itself: 0, above: 0),
        PvCase(sddl: "(A;;0x120089;;;WD)", itself: core.IoOthersIn, above: 0),
        // Read by what is made inside alone, and by the creator of each.
        PvCase(sddl: "(A;OICIIO;GR;;;BU)", itself: core.IoOthersIn, above: 0),
        PvCase(sddl: "(A;OICIIO;GA;;;CO)", itself: 0, above: 0),
        // What is in it can be deleted by others, or it can itself.
        PvCase(sddl: "(A;;0x40;;;BU)", itself: core.IoOthersIn, above: core.IoOthersIn),
        PvCase(sddl: "(A;;SD;;;BU)", itself: core.IoOthersIn, above: core.IoOthersIn),
        PvCase(sddl: "(A;;WD;;;BU)", itself: core.IoOthersIn, above: core.IoOthersIn),
        PvCase(sddl: "(A;;WO;;;BU)", itself: core.IoOthersIn, above: core.IoOthersIn),
        // Only added to.
        PvCase(sddl: "(A;;0x6;;;BU)", itself: core.IoOthersIn, above: 0),
        // A capability of app packages, and with a condition.
        PvCase(sddl: "(A;OICI;FA;;;AC)", itself: 0, above: 0),
        PvCase(sddl: "(XA;;FA;;;BU;(Member_of {SID(BA)}))", itself: core.IoOthersIn, above: core.IoOthersIn),
        PvCase(sddl: "(D;;FA;;;BG)", itself: 0, above: 0),
    ] {
        PvList("-list", c.sddl)
        Assert(PvOthers("-list", false) == c.itself)
        Assert(PvOthers("-list", true) == c.above)
        PvRemove("-list")
    }
    // No list at all lets everybody in.
    PvMake("-list", "D:NO_ACCESS_CONTROL")
    Assert(PvOthers(
        "-list",
        false,
    ) == core.IoOthersIn && PvOthers("-list", true) == core.IoOthersIn)
    PvRemove("-list")
}

test "Private-Owner a descriptor without a whole owner tells nothing" {
    var sid: [68]u8 = [0; 68]
    n := UserSid(mut sid)
    Assert(n > 0)
    var b: [32]u64 = [0; 32]
    OwnRights(sid[0..n], mut b)
    var p := raw.Null[u8]()
    unsafe "b holds what OwnRights wrote, and lives to the end" {
        p = raw.PtrCast[u64, u8](raw.DataMut(mut b))
    }
    owner := int(Get32(p, 4))
    size := owner + n
    Assert(OwnerIn(p, size, sid[0..n]) == core.IoOwnerOwn)
    Assert(OwnerIn(p, size, SidSystem[..]) == core.IoOwnerAnother)
    // Nothing, less than the head, and the SID cut in its head and behind it.
    for cut in [0, 19, owner, owner + 7, size - 1] {
        Assert(OwnerIn(p, cut, sid[0..n]) == core.IoOwnerUnknown)
    }
    // No owner, one inside the head, and one far outside.
    for at in [u32(0), 4, 0x7FFF_FFFF] {
        Put32(p, 4, at)
        Assert(OwnerIn(p, size, sid[0..n]) == core.IoOwnerUnknown)
    }
}
