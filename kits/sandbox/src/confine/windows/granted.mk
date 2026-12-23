// Why: the caller of a removal names a path, and a wrong one must not cost
// the user a directory. A path can also mean something else a moment later.
//
// What: CreateDirectory, which makes a directory for a container, and
// RemoveGranted, which removes only what CreateDirectory made.
//
// How: a path is walked once, by Windows and with links refused. Everything
// after that is about the opened directory. Its own access list must be the
// one that CreateDirectory gave it. A program in the container cannot change
// that list, because its grant includes neither that nor the ownership.

import c.windows
import src.confine.record
import std.raw

// READ_CONTROL, FILE_READ_ATTRIBUTES and SYNCHRONIZE.
const LookAccess: u32 = 0x0012_0080

// The bit of a reparse tag that says that the entry stands for another one.
const StandsForAnother: u32 = 0x2000_0000

// More than the list of CreateDirectory takes.
const DescriptorWords: int = 256

// A container's SID is S-1-15-2 and seven numbers.
const ContainerPrefix: str = "S-1-15-2-"
const ContainerDashes: int = 10

/// Creates the directory at place for the container with this SID, which may
/// change what is below it when modify is set. Fails when it exists. Refused
/// when a parent is a link, since RemoveGranted would refuse it as well.
export CreateDirectory(
    a: &Arena,
    io: Io,
    place: &record.Place,
    container: str,
    modify: bool,
): record.Error|record.Refused!void {
    entries := try LoadEntries(io)
    user := try UserSid(a, io)
    descriptor := try ParseDescriptor(
        a,
        io,
        try record.GrantSddl(a, user, container, modify),
    )
    defer FreeLocal(descriptor)
    (handle, status) := try entries.At(a, place, LookAccess, CreateNew, descriptor)
    if status != 0 {
        try Refusal(status)
        fail record.Failed(code: entries.Code(status), op: "NtCreateFile")
    }
    CloseRaw(handle)
}

/// Removes the directory at place with everything in it, as RemoveDirectory
/// does. Nothing there is success. Refused, with nothing changed, unless it
/// is a directory that CreateDirectory made for the current user and that is
/// reached without a link.
export RemoveGranted(
    a: &Arena,
    io: Io,
    place: &record.Place,
): record.Error|record.Refused!int {
    entries := try LoadEntries(io)
    (handle: directory, status) := try entries.At(a, place, LookAccess, OpenIt, 0)
    if status != 0 {
        try Refusal(status)
        code := entries.Code(status)
        if IsMissing(code) {
            return 0
        }
        fail record.Failed(code, op: "NtCreateFile")
    }
    defer CloseRaw(directory)
    if try IsLink(directory) {
        fail record.Refused(reason: "the directory is a link")
    }
    if !(try IsGranted(a, io, directory)) {
        fail record.Refused(reason: "the directory was not made by CreateDirectory")
    }
    return try RemoveOpened(a, io, directory)
}

// Refusal fails for a status that says what the path leads to.
Refusal(status: i32): record.Refused!void {
    if status == StatusReparsePoint {
        fail record.Refused(reason: "a parent of the directory is a link")
    }
    if status == StatusNotADirectory {
        fail record.Refused(reason: "the path does not name a directory")
    }
}

// IsLink is whether an open directory stands for another one, as a junction
// and a symbolic link do.
IsLink(directory: uint): record.Failed!bool {
    var about := Zero[windows.FileAttributeTagInfo]()
    unsafe "kernel32; about is exactly the record of this class" {
        if windows.GetFileInformationByHandleEx(
            Address(directory),
            windows.FileAttributeTagInfoConst,
            raw.PtrCast[windows.FileAttributeTagInfo, void](raw.OfMut(mut about)),
            Cast[u32](SizeOf[windows.FileAttributeTagInfo]()),
        ) == 0 {
            fail record.Failed(code: LastError(), op: "GetFileInformationByHandleEx")
        }
    }
    return about.file_attributes & Cast[u32](windows.FileAttributeReparsePoint) != 0 &&
        about.reparse_tag & StandsForAnother != 0
}

// IsGranted is whether an open directory has the owner and exactly the
// access list that CreateDirectory gives for some container.
IsGranted(a: &Arena, io: Io, directory: uint): record.Error!bool {
    var room: [DescriptorWords]u64 = [0; DescriptorWords]
    var used: u32 = 0
    var found := ""
    unsafe "advapi32; the call writes at most room, which lives until its text is made" {
        descriptor := raw.PtrCast[u64, void](raw.DataMut(mut room))
        if windows.GetKernelObjectSecurity(
            Address(directory),
            OwnerAndAccess(),
            descriptor,
            Cast[u32](DescriptorWords * 8),
            raw.OfMut(mut used),
        ) == 0 {
            code := LastError()
            if code == i64(windows.ErrorInsufficientBuffer) {
                return false
            }
            fail record.Failed(code, op: "GetKernelObjectSecurity")
        }
        found = try DescriptorText(a, io, raw.Addr(descriptor))
    }
    container := GranteeOf(found)
    if container == "" {
        return false
    }
    // Windows writes some SIDs as two letters, so both texts must be its own.
    user := try UserSid(a, io)
    for modify in [false, true] {
        descriptor := try ParseDescriptor(
            a,
            io,
            try record.GrantSddl(a, user, container, modify),
        )
        defer FreeLocal(descriptor)
        if (try DescriptorText(a, io, descriptor)) == found {
            return true
        }
    }
    return false
}

// GranteeOf is the SID in the last entry of an access list in text form,
// or empty when that is not the SID of a container.
GranteeOf(sddl: str): str from sddl {
    var last := ""
    for part in sddl.Split(";;;") {
        last = part
    }
    if !last.StartsWith(ContainerPrefix) || !last.EndsWith(")") {
        return ""
    }
    var dashes := 0
    for c in last.AsBytes() {
        if c == b'-' {
            dashes += 1
        }
    }
    return if dashes == ContainerDashes { last[0..last.Len() - 1] } else { "" }
}

OwnerAndAccess(): u32 {
    return Cast[u32](windows.OwnerSecurityInformation | windows.DaclSecurityInformation)
}

// DescriptorText copies the owner and the access list of the descriptor at
// this address into a as text.
DescriptorText(a: &Arena, io: Io, descriptor: uint): record.Error!str from a {
    advapi := try SystemLibrary(io, "advapi32.dll")
    defer advapi.Close(io)
    entry := Function(&advapi, "ConvertSecurityDescriptorToStringSecurityDescriptorW") else {
        fail record.Failed(
            code: ErrorProcNotFound,
            op: "ConvertSecurityDescriptorToStringSecurityDescriptorW",
        )
    }
    unsafe "BOOL(PSECURITY_DESCRIPTOR, DWORD, SECURITY_INFORMATION, LPWSTR*, PULONG); the terminated text is copied, then freed once" {
        convert := raw.FnFromAddr[fn(uint, u32, u32, **u16, *u32): i32](entry)
        var p := raw.Null[u16]()
        if convert(
            descriptor,
            SddlRevision,
            OwnerAndAccess(),
            raw.OfMut(mut p),
            raw.Null[u32](),
        ) == 0 {
            fail record.Failed(
                code: LastError(),
                op: "ConvertSecurityDescriptorToStringSecurityDescriptorW",
            )
        }
        defer FreeLocal(raw.Addr(p))
        return try TextAt(a, p)
    }
}
