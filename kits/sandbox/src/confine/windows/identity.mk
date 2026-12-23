// Why: a container needs an identity of its own, and access to a directory
// can be given to it only through that identity.
//
// What: Register, Unregister, Derive and Folder for per-user AppContainer
// profiles, and UserSid.
//
// How: identities travel in their S-1-15-2 text form, so no caller owns
// memory of advapi32. Every buffer Windows allocates is freed in the block
// that received it. A profile is a folder, a mapping from its SID to its
// name, and keys in the user's registry that the container could write to.
// Those keys go as soon as they exist: a program could lock one against its
// owner, and no profile of that name could be made again.

import c.windows
import src.confine.record
import std.ascii
import std.raw
import std.text

const SddlRevision: u32 = 1
const TokenRecordWords: int = 32
const MaxText: int = 32768

// The part of a profile's folder that its container may write to.
const ContainerPart: str = "\\AC"

// Where Windows keeps the profiles, below HKEY_CURRENT_USER.
const Profiles: str = "Software\\Classes\\Local Settings\\Software\\Microsoft\\Windows\\CurrentVersion\\AppContainer"

// TextAt copies the terminated UTF-16 text at p into a.
TextAt(a: &Arena, p: *u16): record.Error!str from a {
    var n := 0
    unsafe "p is a terminated text that a Windows call has just returned" {
        for n < MaxText && raw.Read(raw.Offset(p, n)) != 0 {
            n += 1
        }
        return text.FromUtf16(a, raw.Slice(p, n)) else e {
            match e {
                OutOfMemory { fail OutOfMemory }
                _ {
                    fail record.Failed(
                        code: i64(windows.ErrorNoUnicodeTranslation),
                        op: "FromUtf16",
                    )
                }
            }
        }
    }
}

// SidText copies the text form of the SID at sid into a.
SidText(a: &Arena, io: Io, sid: uint): record.Error!str from a {
    advapi := try SystemLibrary(io, "advapi32.dll")
    defer advapi.Close(io)
    entry := Function(&advapi, "ConvertSidToStringSidW") else {
        fail record.Failed(code: ErrorProcNotFound, op: "ConvertSidToStringSidW")
    }
    unsafe "BOOL(PSID, LPWSTR*); the terminated text is copied, then freed once" {
        convert := raw.FnFromAddr[fn(uint, **u16): i32](entry)
        var p := raw.Null[u16]()
        if convert(sid, raw.OfMut(mut p)) == 0 {
            fail record.Failed(code: LastError(), op: "ConvertSidToStringSidW")
        }
        defer FreeLocal(raw.Addr(p))
        return try TextAt(a, p)
    }
}

/// The SID Windows gives a container of this name. Registers nothing.
export Derive(a: &Arena, io: Io, name: str): record.Error!str from a {
    wide := try Wide(a, name)
    userenv := try SystemLibrary(io, "userenv.dll")
    defer userenv.Close(io)
    entry := Function(&userenv, "DeriveAppContainerSidFromAppContainerName") else {
        fail record.Failed(code: ErrorProcNotFound, op: "DeriveAppContainerSidFromAppContainerName")
    }
    var sid: uint = 0
    unsafe "HRESULT(PCWSTR, PSID*); sid receives one SID, freed below" {
        derive := raw.FnFromAddr[fn(*u16, *uint): i32](entry)
        hr := derive(raw.Data(wide), raw.OfMut(mut sid))
        if hr < 0 {
            fail record.Failed(
                code: HresultCode(hr),
                op: "DeriveAppContainerSidFromAppContainerName",
            )
        }
    }
    defer FreeSid(sid)
    return try SidText(a, io, sid)
}

FreeSid(sid: uint) {
    unsafe "advapi32; sid came from userenv, which asks for FreeSid, and is freed once" {
        _ = windows.FreeSid(raw.FromAddr[void](sid))
    }
}

/// Creates the profile of name for the current user and returns its SID.
/// An existing profile is an error: call Unregister first.
export Register(a: &Arena, io: Io, name: str): record.Error!str from a {
    wide := try Wide(a, name)
    userenv := try SystemLibrary(io, "userenv.dll")
    defer userenv.Close(io)
    entry := Function(&userenv, "CreateAppContainerProfile") else {
        fail record.Failed(code: ErrorProcNotFound, op: "CreateAppContainerProfile")
    }
    var sid: uint = 0
    unsafe "HRESULT(PCWSTR, PCWSTR, PCWSTR, PSID_AND_ATTRIBUTES, DWORD, PSID*); no capability is named" {
        create := raw.FnFromAddr[fn(*u16, *u16, *u16, *void, u32, *uint): i32](entry)
        p := raw.Data(wide)
        hr := create(p, p, p, raw.Null[void](), 0, raw.OfMut(mut sid))
        if hr < 0 {
            fail record.Failed(code: HresultCode(hr), op: "CreateAppContainerProfile")
        }
    }
    defer FreeSid(sid)
    onerr DeleteProfile(a, io, name) else {}
    text := try SidText(a, io, sid)
    try DeleteKeys(a, try a.Fmt("{Profiles}\\Storage\\{name}", (Profiles, name)))
    try DeleteKeys(a, try a.Fmt("{Profiles}\\Mappings\\{text}\\Children", (Profiles, text)))
    return text
}

// DeleteKeys deletes a key of the user with everything below it.
DeleteKeys(a: &Arena, path: str): record.Error!void {
    wide := try Wide(a, path)
    unsafe "advapi32; wide is terminated" {
        user := raw.FromAddr[windows.HkeyStruct](windows.HkeyCurrentUser)
        code := i64(windows.RegDeleteTreeW(user, raw.Data(wide)))
        if code != 0 && code != i64(windows.ErrorFileNotFound) {
            fail record.Failed(code, op: "RegDeleteTreeW")
        }
    }
}

/// Deletes the profile of name with its folder. No profile is success. Gives
/// how many directories had to stay in the folder, as RemoveDirectory does.
/// They lie outside the part of it that the container knows.
export Unregister(a: &Arena, io: Io, name: str): record.Error!int {
    sid := try Derive(a, io, name)
    var folder := try WholeFolder(a, io, name, sid)
    if folder.IsNone() {
        DeleteProfile(a, io, name) else {
            // A folder without a profile, which only a profile can find.
            _ = try Register(a, io, name)
            folder = try WholeFolder(a, io, name, sid)
        }
    }
    // Windows would do this too, but it fails at what a hostile program can
    // leave, and it needs a time that grows with the square of the depth.
    var locked := 0
    if path := folder {
        locked = RemoveDirectory(a, io, path) else e {
            match e {
                OutOfMemory { fail OutOfMemory }
                record.Failed(..) { 0 }
            }
        }
    }
    DeleteProfile(a, io, name) else e {
        if locked == 0 {
            fail e
        }
        return locked
    }
    return 0
}

// WholeFolder is the folder of the profile of name, whose SID is sid, with
// the part that Folder gives in it. It is none without a profile, and none for
// a path that is not the expected one, since everything in it is about to go.
WholeFolder(a: &Arena, io: Io, name: str, sid: str): record.Error!?str from a {
    path := (try Folder(a, io, sid)) else return none
    tail := try a.Fmt("\\Packages\\{name}{ContainerPart}", (name, ContainerPart))
    cut := path.Len() - tail.Len()
    if cut < 0 || !ascii.EqualFold(path.AsBytes()[cut..], tail.AsBytes()) {
        return none
    }
    return some(path[0..path.Len() - ContainerPart.Len()])
}

/// The folder that the container of sid may write to, as Windows tells it. None
/// when the user has no such profile. Nothing says that the folder is there.
export Folder(a: &Arena, io: Io, sid: str): record.Error!?str from a {
    wide := try Wide(a, sid)
    userenv := try SystemLibrary(io, "userenv.dll")
    defer userenv.Close(io)
    entry := Function(&userenv, "GetAppContainerFolderPath") else {
        fail record.Failed(code: ErrorProcNotFound, op: "GetAppContainerFolderPath")
    }
    // Looked up, because linking ole32 brings in user32, and then a program
    // that uses this Kit could not itself run without the window manager.
    combase := try SystemLibrary(io, "combase.dll")
    defer combase.Close(io)
    release := Function(&combase, "CoTaskMemFree") else {
        fail record.Failed(code: ErrorProcNotFound, op: "CoTaskMemFree")
    }
    unsafe "HRESULT(PCWSTR, PWSTR*); the terminated path is copied, then freed once" {
        locate := raw.FnFromAddr[fn(*u16, **u16): i32](entry)
        var found := raw.Null[u16]()
        hr := locate(raw.Data(wide), raw.OfMut(mut found))
        if hr < 0 {
            if HresultCode(hr) == i64(windows.ErrorFileNotFound) {
                return none
            }
            fail record.Failed(code: HresultCode(hr), op: "GetAppContainerFolderPath")
        }
        defer (raw.FnFromAddr[fn(*u16)](release))(found)
        return some(try TextAt(a, found))
    }
}

// DeleteProfile is Windows' own removal of a profile.
DeleteProfile(a: &Arena, io: Io, name: str): record.Error!void {
    wide := try Wide(a, name)
    userenv := try SystemLibrary(io, "userenv.dll")
    defer userenv.Close(io)
    entry := Function(&userenv, "DeleteAppContainerProfile") else {
        fail record.Failed(code: ErrorProcNotFound, op: "DeleteAppContainerProfile")
    }
    unsafe "HRESULT(PCWSTR); wide is terminated" {
        remove := raw.FnFromAddr[fn(*u16): i32](entry)
        hr := remove(raw.Data(wide))
        if hr < 0 {
            fail record.Failed(code: HresultCode(hr), op: "DeleteAppContainerProfile")
        }
    }
}

// UserSid is the SID of the user this process runs as.
UserSid(a: &Arena, io: Io): record.Error!str from a {
    var answer: [TokenRecordWords]u64 = [0; TokenRecordWords]
    var sid: uint = 0
    unsafe "advapi32; the aligned answer holds TOKEN_USER and the SID it points to" {
        var token := raw.Null[void]()
        if windows.OpenProcessToken(
            windows.GetCurrentProcess(),
            Cast[u32](windows.TokenQuery),
            raw.OfMut(mut token),
        ) == 0 {
            fail record.Failed(code: LastError(), op: "OpenProcessToken")
        }
        defer CloseRaw(raw.Addr(token))
        try TokenRecord(token, windows.TokenUserConst, mut answer)
        held := raw.Read(raw.PtrCast[u64, windows.TokenUser](raw.Data(&answer)))
        sid = raw.Addr(held.user.sid)
    }
    return try SidText(a, io, sid)
}

// TokenRecord fills answer with one variable-sized record about token.
TokenRecord(token: *void, class: i32, answer: mut []u64): record.Failed!void {
    var used: u32 = 0
    unsafe "advapi32; the call writes at most the size of the aligned answer" {
        if windows.GetTokenInformation(
            token,
            class,
            raw.PtrCast[u64, void](raw.DataMut(answer)),
            Cast[u32](answer.Len() * 8),
            raw.OfMut(mut used),
        ) == 0 {
            fail record.Failed(code: LastError(), op: "GetTokenInformation")
        }
    }
}

// ParseDescriptor gives the address of the security descriptor that sddl
// states. The caller frees it with FreeLocal.
ParseDescriptor(a: &Arena, io: Io, sddl: str): record.Error!uint {
    wide := try Wide(a, sddl)
    advapi := try SystemLibrary(io, "advapi32.dll")
    defer advapi.Close(io)
    entry := Function(&advapi, "ConvertStringSecurityDescriptorToSecurityDescriptorW") else {
        fail record.Failed(
            code: ErrorProcNotFound,
            op: "ConvertStringSecurityDescriptorToSecurityDescriptorW",
        )
    }
    unsafe "BOOL(LPCWSTR, DWORD, PSECURITY_DESCRIPTOR*, PULONG); the caller owns the descriptor" {
        convert := raw.FnFromAddr[fn(*u16, u32, **void, *u32): i32](entry)
        var descriptor := raw.Null[void]()
        if convert(
            raw.Data(wide),
            SddlRevision,
            raw.OfMut(mut descriptor),
            raw.Null[u32](),
        ) == 0 {
            fail record.Failed(
                code: LastError(),
                op: "ConvertStringSecurityDescriptorToSecurityDescriptorW",
            )
        }
        return raw.Addr(descriptor)
    }
}

FreeLocal(at: uint) {
    unsafe "kernel32; at came from LocalAlloc and is freed once" {
        _ = windows.LocalFree(raw.FromAddr[void](at))
    }
}
