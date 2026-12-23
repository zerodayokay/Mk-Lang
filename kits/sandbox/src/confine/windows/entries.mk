// Why: the entries of a directory that a hostile program filled can be named
// safely only relative to the open directory, which Win32 does not offer.
//
// What: Entries, which opens, creates and renames them through ntdll and
// finds a directory without passing a link, and Dispose and SetAccess, which
// act on an open one.
//
// How: every entry is opened as itself, so a link is never followed. That
// holds for the open directory as well, which a program can turn into a link
// after it was opened. ntdll takes a name as it is, also one that Win32
// would read differently.

import c.windows
import src.confine.record
import std.dl
import std.raw

// OBJ_CASE_INSENSITIVE and OBJ_DONT_REPARSE.
const AnyCase: u32 = 0x40
const NoLinks: u32 = 0x1000

const StatusReparsePoint: i32 = -0x3FFF_FAF5
const StatusNotADirectory: i32 = -0x3FFF_FEFD

// FILE_READ_ATTRIBUTES and SYNCHRONIZE.
const PassAccess: u32 = 0x0010_0080

// Room for a decimal int.
const NameUnits: int = 20

const ShareAll: u32 = 7
const OpenIt: u32 = 1
const CreateNew: u32 = 2

// The options of NtCreateFile: FILE_OPEN_FOR_BACKUP_INTENT and
// FILE_OPEN_REPARSE_POINT for every entry, then what it must be.
const AsItself: u32 = 0x0020_4000
const IsDirectory: u32 = 1
const IsNotDirectory: u32 = 0x40
const Synchronous: u32 = 0x20

const FileRenameInformation: u32 = 10

// The three records of ntdll that windows.h does not declare.
struct UnicodeString {
    length: u16
    maximum: u16
    buffer: uint
}

struct ObjectAttributes {
    length: u32
    root: uint
    name: uint
    attributes: u32
    descriptor: uint
    quality: uint
}

struct IoStatus {
    status: uint
    information: uint
}

// Rename is FILE_RENAME_INFORMATION with room for a number.
struct Rename {
    flags: u32
    root: uint
    length: u32
    name: [NameUnits]u16
}

type CreateFile = fn(
    *uint,
    u32,
    *ObjectAttributes,
    *IoStatus,
    uint,
    u32,
    u32,
    u32,
    u32,
    uint,
    u32,
): i32

// Entries holds the addresses of the functions of ntdll that it calls.
struct Entries {
    create: uint
    set: uint
    explain: uint
}

LoadEntries(io: Io): record.Failed!Entries {
    ntdll := try SystemLibrary(io, "ntdll.dll")
    // Every process keeps ntdll loaded, so the addresses stay good.
    defer ntdll.Close(io)
    return Entries(
        create: try Required(&ntdll, "NtCreateFile"),
        set: try Required(&ntdll, "NtSetInformationFile"),
        explain: try Required(&ntdll, "RtlNtStatusToDosError"),
    )
}

Required(lib: &dl.Library, name: str): record.Failed!uint {
    return Function(lib, name) else {
        fail record.Failed(code: ErrorProcNotFound, op: "GetProcAddress")
    }
}

// Code is the Win32 error that status stands for.
Entries.Code(&self, status: i32): i64 {
    unsafe "ULONG(NTSTATUS); reads nothing else" {
        return i64((raw.FnFromAddr[fn(i32): u32](self.explain))(status))
    }
}

// Open opens or creates the entry name of the directory parent, never
// what a link there points to. No name is the directory itself. descriptor
// is for a new entry, or 0. The handle is 0 when status is not.
Entries.Open(
    &self,
    parent: uint,
    name: []u16,
    access: u32,
    options: u32,
    how: u32,
    descriptor: uint,
): (handle: uint, status: i32) {
    return self.Call(parent, name, NoLinks, access, options, how, descriptor)
}

// At opens or creates the directory at place. StatusReparsePoint says that
// a parent is a link. The directory itself may be one, and is opened as it.
Entries.At(
    &self,
    a: &Arena,
    place: &record.Place,
    access: u32,
    how: u32,
    descriptor: uint,
): OutOfMemory!(handle: uint, status: i32) {
    root := try Wide(a, try a.Fmt("\\??\\{d}", (d: place.drive)))
    below := try Wide(a, place.below)
    // A drive is a link too, one that belongs to Windows.
    (handle: drive, status) := self.Call(
        0,
        root[0..root.Len() - 1],
        AnyCase,
        PassAccess,
        IsDirectory | Synchronous,
        OpenIt,
        0,
    )
    if status != 0 {
        return (handle: 0, status)
    }
    defer CloseRaw(drive)
    return self.Call(
        drive,
        below[0..below.Len() - 1],
        AnyCase | NoLinks,
        access,
        IsDirectory | Synchronous,
        how,
        descriptor,
    )
}

Entries.Call(
    &self,
    parent: uint,
    name: []u16,
    lookup: u32,
    access: u32,
    options: u32,
    how: u32,
    descriptor: uint,
): (handle: uint, status: i32) {
    bytes := Cast[u16](name.Len() * 2)
    var handle: uint = 0
    var result := Zero[IoStatus]()
    unsafe "ntdll; every record and the name live until the call returns" {
        text := UnicodeString(length: bytes, maximum: bytes, buffer: raw.Addr(raw.Data(name)))
        attributes := ObjectAttributes(
            length: Cast[u32](SizeOf[ObjectAttributes]()),
            root: parent,
            name: raw.Addr(raw.Of(&text)),
            attributes: lookup,
            descriptor,
            quality: 0,
        )
        create := raw.FnFromAddr[CreateFile](self.create)
        status := create(
            raw.OfMut(mut handle),
            access,
            raw.Of(&attributes),
            raw.OfMut(mut result),
            0,
            0,
            ShareAll,
            how,
            options | AsItself,
            0,
            0,
        )
        return (handle: if status == 0 { handle } else { 0 }, status)
    }
}

// Move renames an open entry to number n of the open directory to.
Entries.Move(&self, entry: uint, to: uint, n: int): i32 {
    var name := Rename(flags: 0, root: to, length: 0, name: [0; NameUnits])
    name.length = Cast[u32](Digits(n, mut name.name) * 2)
    var result := Zero[IoStatus]()
    unsafe "NTSTATUS(HANDLE, PIO_STATUS_BLOCK, PVOID, ULONG, FILE_INFORMATION_CLASS); both records are live" {
        set := raw.FnFromAddr[fn(uint, *IoStatus, *Rename, u32, u32): i32](self.set)
        return set(
            entry,
            raw.OfMut(mut result),
            raw.OfMut(mut name),
            Cast[u32](SizeOf[Rename]()),
            FileRenameInformation,
        )
    }
}

// Dispose deletes the open entry itself and gives 0 or the error. Its name
// is free at once, whoever else has it open.
Dispose(entry: uint): i64 {
    var how := windows.FileDispositionInfoEx(flags: Cast[u32](windows.FileDispositionFlagDelete |
        windows.FileDispositionFlagPosixSemantics |
        windows.FileDispositionFlagIgnoreReadonlyAttribute))
    unsafe "kernel32; how is exactly the record of this class" {
        done := windows.SetFileInformationByHandle(
            Address(entry),
            windows.FileDispositionInfoExConst,
            raw.PtrCast[windows.FileDispositionInfoEx, void](raw.OfMut(mut how)),
            Cast[u32](SizeOf[windows.FileDispositionInfoEx]()),
        )
        return if done == 0 { LastError() } else { 0 }
    }
}

// SetAccess gives the open entry, and nothing else, the access list of
// descriptor.
SetAccess(entry: uint, descriptor: uint): bool {
    unsafe "advapi32; the caller keeps the descriptor alive" {
        return windows.SetKernelObjectSecurity(
            Address(entry),
            Cast[u32](windows.DaclSecurityInformation) | windows.ProtectedDaclSecurityInformation,
            Address(descriptor),
        ) != 0
    }
}

// Digits writes n in decimal to units and gives how many it took.
Digits(n: int, units: mut [NameUnits]u16): int {
    var len := 1
    var rest := n / 10
    for rest > 0 {
        len += 1
        rest /= 10
    }
    rest = n
    for i in 0..len {
        units[len - 1 - i] = Cast[u16](48 + rest % 10)
        rest /= 10
    }
    return len
}
