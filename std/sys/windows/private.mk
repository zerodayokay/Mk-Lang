// Why: a new directory takes its rights from the one above it, and on a data
// drive those usually let every account of the machine change what is inside.
// A program that keeps somebody's work there needs a directory of its own,
// and needs to see whether an existing one is open to others.
//
// What: MakePrivateDir, HoldDir and HoldPrivateDir, OthersAt, OthersOf and
// EntryAt, and UserSid, the account this process runs as.
//
// How: the security descriptor is built here as bytes and given to the step that
// makes the directory, so it never exists with other rights. A file system
// without rights ignores it, therefore the rights are read back.
//
// Whoever may rename a directory above can put something else at a path between
// two looks at it, so a held directory is opened once and asked by its handle.
// The handle can list, and is shared for reading and writing only. NTFS then
// lets nobody rename, delete or replace the directory, and renames none above it
// while anything below is open. CreateFileW makes a directory when it is given
// CREATE_NEW, FILE_ATTRIBUTE_DIRECTORY and the flags for backups and POSIX
// names, and unlike CreateDirectoryW it returns the handle.
//
// OthersAt reads owner and access list with GetKernelObjectSecurity, each in
// a call of its own: whoever owns a file chooses how long its list is, and must
// not hide behind it. It collects what the list allows to accounts other than
// this one and the system's own. advapi32 binds lazily (advapi32.lazy.def).

import std.core
import std.raw

extern GetKernelObjectSecurity(h: uint, what: u32, sd: *u8, size: u32, need: *u32): i32
extern GetTokenInformation(token: uint, class: u32, out: *u8, size: u32, need: *u32): i32
extern OpenProcessToken(process: uint, access: u32, token: *uint): i32

const TokenQueryAccess: u32 = 8
const TokenUserClass: u32 = 1
const ReadControlAccess: u32 = 0x0002_0000
// HoldShare is FILE_SHARE_READ | FILE_SHARE_WRITE.
const HoldShare: u32 = 3
const FlagPosixNames: u32 = 0x0100_0000
// OWNER_SECURITY_INFORMATION and DACL_SECURITY_INFORMATION.
const RightsOwner: u32 = 1
const RightsList: u32 = 4
// RightsSmall is the room for a list on the stack, RightsMost what every
// descriptor fits in: a list has at most 65,535 bytes.
const RightsSmall: int = 8192
const RightsMost: int = 69_632
// SE_SELF_RELATIVE | SE_DACL_PROTECTED | SE_DACL_PRESENT.
const RightsControl: u16 = 0x9004
const RightsProtected: u16 = 0x1000
const RightsPresent: u16 = 0x0004
// FILE_ALL_ACCESS.
const RightsAll: u32 = 0x001F_01FF
// FILE_READ_ATTRIBUTES | READ_CONTROL | SYNCHRONIZE: they tell nothing of
// the contents and change nothing.
const RightsHarmless: u32 = 0x0012_0080
// FILE_DELETE_CHILD | WRITE_DAC | WRITE_OWNER | GENERIC_ALL: with one of
// them on a directory, what is in it can be renamed or replaced.
const RightsOver: u32 = 0x100C_0040
const RightsDelete: u32 = 0x0001_0000
// CONTAINER_INHERIT_ACE | OBJECT_INHERIT_ACE, and INHERIT_ONLY_ACE.
const AceInherit: u8 = 3
const AceInheritOnly: u8 = 8
// FileStandardInfo.
const InfoStandard: u32 = 1
// FileRemoteProtocolInfo and the size of its record.
const InfoRemote: u32 = 13
const InfoRemoteBytes: u32 = 116
// OthersNothing is OthersOf's answer when nothing can be told.
const OthersNothing: i64 = core.IoOthersUnknown | core.IoOthersOwnerUnknown
// SidMax is the most bytes a SID has: a head of 8 and 15 numbers.
const SidMax: int = 68
// S-1-5-18, the system, and S-1-5-32-544, the Administrators.
const SidSystem: [12]u8 = [1, 1, 0, 0, 0, 0, 0, 5, 18, 0, 0, 0]
const SidAdmins: [16]u8 = [1, 2, 0, 0, 0, 0, 0, 5, 32, 0, 0, 0, 32, 2, 0, 0]
// The numbers of NT SERVICE\TrustedInstaller, which owns Windows' own files.
const SidInstaller: [6]u32 = [
    80,
    956_008_885,
    3_418_522_649,
    1_831_038_044,
    1_853_292_631,
    2_271_478_464,
]

// SidBytes is the size of the SID at p.
SidBytes(p: *u8): int {
    unsafe "p has a SID's head of 8 bytes" {
        return 8 + 4 * int(raw.Read(raw.Offset(p, 1)) & 15)
    }
}

// UserSid writes the SID of the account this process runs as into out and
// returns its size, 0 when the system does not tell. It is the token's user:
// the token's owner is the Administrators for an elevated program, and the
// same person without elevation is not one of them. O(1) system calls.
UserSid(out: mut [68]u8): int {
    if !LazyPresent(OpenProcessToken) || !LazyPresent(GetTokenInformation) {
        return 0
    }
    var b: [16]u64 = [0; 16]
    var token: uint = 0
    var need: u32 = 0
    unsafe "advapi32; b has room for a TOKEN_USER and its SID, whose address is the first word" {
        if OpenProcessToken(GetCurrentProcess(), TokenQueryAccess, raw.OfMut(mut token)) == 0 {
            return 0
        }
        q := raw.PtrCast[u64, u8](raw.DataMut(mut b))
        ok := GetTokenInformation(token, TokenUserClass, q, 128, raw.OfMut(mut need)) != 0
        _ = CloseHandle(token)
        if !ok {
            return 0
        }
        sid := raw.FromAddr[u8](Trunc[uint](b[0]))
        n := SidBytes(sid)
        for i in 0..n {
            out[i] = raw.Read(raw.Offset(sid, i))
        }
        return n
    }
}

// PutSid copies sid to p + at and returns the place behind it.
PutSid(p: *u8, at: int, sid: []u8): int {
    for i, x in sid {
        unsafe "the caller's block has room for sid at at" {
            raw.Write(raw.Offset(p, at + i), x)
        }
    }
    return at + sid.Len()
}

// PutAce writes an entry that gives sid everything, here and in all that is
// made inside, and returns the place behind it.
PutAce(p: *u8, at: int, sid: []u8): int {
    unsafe "the caller's block has room for the entry at at" {
        raw.Write(raw.Offset(p, at), 0)
        raw.Write(raw.Offset(p, at + 1), AceInherit)
    }
    Put16(p, at + 2, Trunc[u16](8 + sid.Len()))
    Put32(p, at + 4, RightsAll)
    return PutSid(p, at + 8, sid)
}

// OwnRights fills b with a self-relative security descriptor: me is the owner,
// me, the system and the Administrators may do everything, and nothing comes
// from above.
OwnRights(me: []u8, b: mut [32]u64) {
    var p := raw.Null[u8]()
    unsafe "b's 256 bytes hold the two heads and what OwnRights puts behind them, 20 + 8 + 76 + 20 + 24 + 68 at most" {
        p = raw.PtrCast[u64, u8](raw.DataMut(b))
    }
    dacl := 20
    var at := PutAce(p, dacl + 8, me)
    at = PutAce(p, at, SidSystem[..])
    at = PutAce(p, at, SidAdmins[..])
    Put16(p, 0, 1)
    Put16(p, 2, RightsControl)
    Put32(p, 4, Trunc[u32](at))
    Put32(p, 16, Trunc[u32](dacl))
    Put16(p, dacl, 2)
    Put16(p, dacl + 2, Trunc[u16](at - dacl))
    Put16(p, dacl + 4, 3)
    _ = PutSid(p, at, me)
}

SameSid(a: []u8, b: []u8): bool {
    for i, x in a {
        if i >= b.Len() || x != b[i] {
            return false
        }
    }
    return a.Len() == b.Len()
}

// Trusted reports whether the SID at p is no other account's: me, the system,
// the Administrators, TrustedInstaller, the placeholders for a creator and an
// owner (S-1-3-0 and S-1-3-4), or an app package or capability (S-1-15), which
// opens nothing that the account of the app may not open itself.
Trusted(p: *u8, me: []u8): bool {
    n := SidBytes(p)
    unsafe "the SID at p has n bytes" {
        sid := raw.Slice(p, n)
        if SameSid(sid, me) || SameSid(sid, SidSystem[..]) || SameSid(sid, SidAdmins[..]) {
            return true
        }
        if sid[2] != 0 || sid[3] != 0 || sid[4] != 0 || sid[5] != 0 || sid[6] != 0 || n < 12 {
            return false
        }
        if sid[7] == 3 {
            return n == 12 && (Get32(p, 8) == 0 || Get32(p, 8) == 4)
        }
        if sid[7] == 5 && n == 32 {
            for i, x in SidInstaller {
                if Get32(p, 8 + 4 * i) != x {
                    return false
                }
            }
            return true
        }
        return sid[7] == 15
    }
}

// OwnerIn is the core.IoOwner* of the descriptor of size bytes at p: Another
// when its owner is not Trusted, Unknown when it names none or none that is
// whole.
OwnerIn(p: *u8, size: int, me: []u8): i64 {
    if size < 20 {
        return core.IoOwnerUnknown
    }
    owner := int(Get32(p, 4))
    if owner < 20 || owner + 8 > size {
        return core.IoOwnerUnknown
    }
    unsafe "the offset is checked against size before it is read" {
        o := raw.Offset(p, owner)
        if owner + SidBytes(o) > size {
            return core.IoOwnerUnknown
        }
        return if Trusted(o, me) { core.IoOwnerOwn } else { core.IoOwnerAnother }
    }
}

// OthersRights is every right that the access list in the descriptor of size
// bytes at p allows to an account that is not Trusted, or -1 when it has an
// entry of a kind that is not known here. An object without an access list is
// open. An entry that denies something is not counted. With inherited the
// entries count that only what is made inside will get.
OthersRights(p: *u8, size: int, me: []u8, inherited: bool): i64 {
    if size < 20 {
        return -1
    }
    dacl := int(Get32(p, 16))
    if (Get16(p, 2) & RightsPresent) == 0 || dacl == 0 {
        return i64(RightsAll)
    }
    if dacl + 8 > size {
        return -1
    }
    unsafe "each offset is checked against size before it is read" {
        var rights: u32 = 0
        var at := dacl + 8
        for _ in 0..int(Get16(p, dacl + 4)) {
            if at + 16 > size {
                return -1
            }
            kind := raw.Read(raw.Offset(p, at))
            flags := raw.Read(raw.Offset(p, at + 1))
            n := int(Get16(p, at + 2))
            // ACCESS_ALLOWED and ACCESS_DENIED, and both with a condition.
            allows := kind == 0 || kind == 9
            if (!allows && kind != 1 && kind != 10) || n < 16 || at + n > size {
                return -1
            }
            sid := raw.Offset(p, at + 8)
            if 8 + SidBytes(sid) > n {
                return -1
            }
            if allows && (inherited || (flags & AceInheritOnly) == 0) && !Trusted(sid, me) {
                rights |= Get32(p, at + 4)
            }
            at += n
        }
        return i64(rights)
    }
}

// ReadOwner is the core.IoOwner* of h's object, which is open for READ_CONTROL.
ReadOwner(h: uint, me: []u8): i64 {
    // A head of 20 bytes and one SID.
    var b: [16]u64 = [0; 16]
    var need: u32 = 0
    unsafe "advapi32; b has 128 bytes, of which the call fills need" {
        p := raw.PtrCast[u64, u8](raw.DataMut(mut b))
        if GetKernelObjectSecurity(h, RightsOwner, p, 128, raw.OfMut(mut need)) == 0 {
            return core.IoOwnerUnknown
        }
        return OwnerIn(p, int(need), me)
    }
}

// Rights is what others may do with one object: what its access list allows
// them (OthersRights) and whether the list stands alone, without what the
// directory above has.
struct Rights {
    others: i64
    alone: bool
}

// ReadRights reads the access list of h's object, which is open for
// READ_CONTROL. A list too long for the stack goes to mapped pages with room
// for the longest there is, so that no list grows out of them between two calls.
// One that cannot be read allows -1.
ReadRights(h: uint, me: []u8, inherited: bool): Rights {
    var small: [1024]u64 = [0; 1024]
    var need: u32 = 0
    var r := Rights(others: -1, alone: false)
    unsafe "advapi32; p has the room that is passed, of which the call fills need, and map is given back once" {
        var p := raw.PtrCast[u64, u8](raw.DataMut(mut small))
        var map := raw.Null[u8]()
        var ok := GetKernelObjectSecurity(
            h,
            RightsList,
            p,
            Trunc[u32](RightsSmall),
            raw.OfMut(mut need),
        ) != 0
        if !ok && int(need) > RightsSmall {
            map = Reserve(RightsMost, 4096)
            if !raw.IsNull(map) && Commit(map, RightsMost) {
                p = map
                ok = GetKernelObjectSecurity(
                    h,
                    RightsList,
                    p,
                    Trunc[u32](RightsMost),
                    raw.OfMut(mut need),
                ) != 0
            }
        }
        if ok {
            r.others = OthersRights(p, int(need), me, inherited)
            r.alone = (Get16(p, 2) & RightsProtected) != 0
        }
        FreeMap(map, RightsMost)
    }
    return r
}

// OnShare reports whether h is on a network share, where the accounts are
// another machine's and the server has rights of its own for all of it.
OnShare(h: uint): bool {
    var info: [16]u64 = [0; 16]
    unsafe "kernel32; info holds a FILE_REMOTE_PROTOCOL_INFO" {
        return GetFileInformationByHandleEx(
            h,
            InfoRemote,
            raw.PtrCast[u64, u8](raw.DataMut(mut info)),
            InfoRemoteBytes,
        ) != 0
    }
}

/// MakePrivateDir makes the directory p with rights of its own from its first
/// moment: this process's user owns it, the user, the system and the
/// Administrators may do everything, nothing is inherited from above, and
/// what is made inside inherits this. Exists when anything is at p.
/// Unsupported, with nothing left at p, on a file system that keeps no rights
/// and on a network share.
/// O(1) system calls; the path converts as MakeDir's.
export MakePrivateDir(p: []u8): OsResult {
    r := HoldPrivateDir(p)
    if r.err != core.SysErr.None {
        return r
    }
    _ = Close(Trunc[uint](r.value))
    return Ok(0)
}

/// HoldPrivateDir is MakePrivateDir whose value is the new directory's handle,
/// which holds it as HoldDir's does. The step that makes the directory opens it.
/// A link at p is something at p, wherever it leads: without
/// FILE_FLAG_OPEN_REPARSE_POINT the directory would be made at the place that a
/// link to nothing names.
export HoldPrivateDir(p: []u8): OsResult {
    var sid: [68]u8 = [0; 68]
    n := UserSid(mut sid)
    if n == 0 || !LazyPresent(GetKernelObjectSecurity) {
        return FailWith(core.SysErr.Unsupported)
    }
    me := sid[0..n]
    var small: [1024]u16 = [0; 1024]
    w := WidePath(PathOf(p), mut small)
    if w.err != core.SysErr.None {
        return FailWith(w.err)
    }
    var rights: [32]u64 = [0; 32]
    OwnRights(me, mut rights)
    var r := Ok(0)
    unsafe "kernel32; w.p is NUL-terminated, rights lives as long as the call, and h is closed when it is not returned" {
        // SECURITY_ATTRIBUTES.
        var sa: [3]uint = [24, raw.Addr(raw.Data(&rights)), 0]
        h := CreateFileW(
            w.p,
            FileListDirectory | FileReadAttributes | ReadControlAccess,
            HoldShare,
            raw.PtrCast[uint, u8](raw.DataMut(mut sa)),
            CreateNew,
            AttributeDirectory | FlagBackupSemantics | FlagPosixNames | FlagOpenReparsePoint,
            0,
        )
        if h == InvalidHandle {
            r = LastCall()
            FreePath(w)
            return r
        }
        r = Ok(Trunc[i64](h))
        got := ReadRights(h, me, true)
        if ReadOwner(h, me) != core.IoOwnerOwn || got.others != 0 || !got.alone || OnShare(h) {
            _ = CloseHandle(h)
            _ = RemoveDirectoryW(w.p)
            r = FailWith(core.SysErr.Unsupported)
        }
    }
    FreePath(w)
    return r
}

/// HoldDir opens the directory p and follows links on the way. value is a
/// handle that OthersOf and HandlePath take. Until it is closed nobody can
/// rename, delete or replace the directory, nor rename one above it.
/// NotDirectory for anything else, Denied where p may not be listed or
/// somebody has it open to delete or rename it.
/// O(1) system calls; the path converts as MakeDir's.
export HoldDir(p: []u8): OsResult {
    var small: [1024]u16 = [0; 1024]
    w := WidePath(PathOf(p), mut small)
    if w.err != core.SysErr.None {
        return FailWith(w.err)
    }
    r := OpenAsking(w.p, FileListDirectory | FileReadAttributes, HoldShare, FlagBackupSemantics)
    FreePath(w)
    if r.err == core.SysErr.None && TagOf(Trunc[uint](r.value)) != core.IoKindDir {
        _ = Close(Trunc[uint](r.value))
        return FailWith(core.SysErr.NotDirectory)
    }
    return r
}

// OpenAsking opens what is at the NUL-terminated p with access and the right to
// read its rights, or without that when it is denied: the rights are unknown
// then.
OpenAsking(p: *u16, access: u32, share: u32, flags: u32): OsResult {
    var r := Ok(0)
    for more in [ReadControlAccess, 0] {
        unsafe "kernel32; p is NUL-terminated" {
            h := CreateFileW(p, access | more, share, raw.Null[u8](), OpenExisting, flags, 0)
            if h != InvalidHandle {
                return Ok(Trunc[i64](h))
            }
            r = LastCall()
        }
        if r.err != core.SysErr.Denied {
            break
        }
    }
    return r
}

/// EntryAt looks at the entry name inside the directory that dir has open, and
/// never at what a link leads to. p is the entry's resolved path. w.a and w.d are
/// those of core.IoOpEntryAt, and value is what OthersOf answers for it.
/// InvalidPath for a name that a path without \\?\ cannot say (SameWhenPlain): a
/// program that is told NotFound for x. would then make or replace x.
/// O(1) system calls; the path converts as RemoveAt's.
export EntryAt(dir: uint, name: []u8, p: []u8, w: mut core.IoWords): OsResult {
    var small: [1024]u16 = [0; 1024]
    if !NameAt(name, true) {
        return FailWith(core.SysErr.InvalidPath)
    }
    units := Wide(PathOf(name), mut small) - 1
    if units < 0 || !SameWhenPlain(raw.Data(&small), units, 0) {
        return FailWith(core.SysErr.InvalidPath)
    }
    path := AtPath(dir, "".AsBytes(), name, mut small)
    if path.err != core.SysErr.None {
        return FailWith(path.err)
    }
    r := OpenAsking(
        path.p,
        FileReadAttributes,
        ShareAll,
        FlagBackupSemantics | FlagOpenReparsePoint,
    )
    FreePath(path)
    if r.err != core.SysErr.None {
        return r
    }
    h := Trunc[uint](r.value)
    w.a = i64(TagOf(h))
    w.d = NamesOf(h)
    others := OthersOf(h, p, false)
    _ = Close(h)
    return others
}

// NamesOf is the number of hard links to what h has open, 0 when that cannot be
// told.
NamesOf(h: uint): i64 {
    var info: [3]u64 = [0; 3]
    unsafe "kernel32; info holds a FILE_STANDARD_INFO of 24 bytes" {
        b := raw.PtrCast[u64, u8](raw.DataMut(mut info))
        if GetFileInformationByHandleEx(h, InfoStandard, b, 24) == 0 {
            return 0
        }
        return i64(Get32(b, 16))
    }
}

/// OthersAt looks at the resolved path p alone. value has core.IoOthersIn
/// when an account other than this one, the system and the Administrators may
/// use it, or, with above, may rename or replace what is in the directory p,
/// and core.IoOthersUnknown when that cannot be told. Without above it also has
/// core.IoOthersOwner when the owner is another account, whatever the access
/// list says, or core.IoOthersOwnerUnknown when that cannot be told. Neither
/// can be on a network share, or where this process may not read the rights. A
/// closed directory on the way keeps nobody from what is below it, so
/// core.IoOthersOut never comes.
/// O(1) system calls; maps pages only for a long access list, and the path
/// converts as MakeDir's.
export OthersAt(p: []u8, above: bool): OsResult {
    var small: [1024]u16 = [0; 1024]
    w := WidePath(PathOf(p), mut small)
    if w.err != core.SysErr.None {
        return FailWith(w.err)
    }
    var h := InvalidHandle
    unsafe "kernel32; w.p is NUL-terminated" {
        h = CreateFileW(
            w.p,
            ReadControlAccess,
            ShareAll,
            raw.Null[u8](),
            OpenExisting,
            FlagBackupSemantics,
            0,
        )
    }
    if h == InvalidHandle {
        r := LastCall()
        FreePath(w)
        return if r.err == core.SysErr.Denied { Ok(OthersNothing) } else { r }
    }
    FreePath(w)
    r := OthersOf(h, p, above)
    unsafe "h is closed once" {
        _ = CloseHandle(h)
    }
    return r
}

/// OthersOf is OthersAt for what h has open, at the resolved path p. What h may
/// not read is unknown.
/// O(1) system calls; maps pages only for a long access list.
export OthersOf(h: uint, p: []u8, above: bool): OsResult {
    var sid: [68]u8 = [0; 68]
    n := UserSid(mut sid)
    // A path without a drive letter is a share or a volume with no place.
    if n == 0 || !LazyPresent(GetKernelObjectSecurity) || p.Len() < 3 || p[1] != b':' || OnShare(h) {
        return Ok(OthersNothing)
    }
    owner := ReadOwner(h, sid[0..n])
    rights := ReadRights(h, sid[0..n], !above)
    if owner == core.IoOwnerAnother {
        return Ok(if above { core.IoOthersIn } else { core.IoOthersIn | core.IoOthersOwner })
    }
    // Nobody can rename the root of a drive.
    over := if p.Len() == 3 { RightsOver } else { RightsOver | RightsDelete }
    mask := if above { over } else { ~RightsHarmless }
    open := rights.others >= 0 && (Trunc[u32](rights.others) & mask) != 0
    var v := if open { core.IoOthersIn } else { 0 }
    if owner == core.IoOwnerUnknown {
        v |= core.IoOthersOwnerUnknown
    }
    if !open && (rights.others < 0 || owner == core.IoOwnerUnknown) {
        v |= core.IoOthersUnknown
    }
    return Ok(v)
}
