// Why: a program that may write to a directory can make it hard to remove.
// It can plant links that lead out of it, lock its owner out of a part of
// it, nest it deeper than a path can say, and change it meanwhile.
//
// What: RemoveDirectory, which removes such a directory and nothing else, and
// RemoveOpened for one that is open already.
//
// How: the directory is opened once, and every pass works on that one. Every
// entry is opened relative to its open directory and as itself, so no link
// is ever followed and no path is ever long. A directory found
// anywhere below is first moved into one new directory, the pool, under a
// number, and emptied there. So depth costs nothing and the numbers are the
// only list to keep. The pool admits this user alone and has a random name.
// Only a directory gets a new access list, because a file can be a hard link
// and share its own with a file elsewhere. A file needs none: whoever may
// delete the children of a directory may delete each of them, if DELETE is
// all it asks for.

import c.windows
import src.confine.record
import std.raw
import std.runtime

// How often to try again while something else holds an entry open.
const Passes: int = 5
const PauseMs: u32 = 50

// FILE_LIST_DIRECTORY, FILE_ADD_SUBDIRECTORY, DELETE and SYNCHRONIZE.
const PoolAccess: u32 = 0x0011_0005
const StatusAccessDenied: i32 = -0x3FFF_FFDE
const ErrorDirNotEmpty: i64 = 145

const ListBytes: int = 65536

// A listed entry can end a few bytes before its record type does.
const ListSlack: int = 16
const NameOffset: int = 68

// Removal is the state of one RemoveOpened, in its frame. moved counts
// the directories in the pool, and locked those of them that this user may
// not open. code and op are the first failure of a pass.
struct Removal {
    directory: uint
    descriptor: uint
    list: uint
    pool_name: [NameUnits]u16
    entries: Entries
    moved: int
    locked: int
    code: i64
    op: str
}

// RemoveDirectory removes the directory path with everything in it, whoever
// made it, so path is never one that a caller of the Kit gave. Nothing at
// path is success, and a link at path goes itself. The result is that of
// RemoveOpened.
RemoveDirectory(a: &Arena, io: Io, path: str): record.Error!int {
    wide := try Wide(a, path)
    var directory: uint = 0
    unsafe "kernel32; wide is terminated" {
        directory = raw.Addr(windows.CreateFileW(
            raw.Data(wide),
            PassAccess,
            ShareAll,
            raw.Null[windows.SecurityAttributes](),
            Cast[u32](windows.OpenExisting),
            Cast[u32](windows.FileFlagBackupSemantics | windows.FileFlagOpenReparsePoint),
            raw.Null[void](),
        ))
    }
    if directory == windows.InvalidHandleValue {
        code := LastError()
        if IsMissing(code) {
            return 0
        }
        fail record.Failed(code, op: "CreateFileW")
    }
    defer CloseRaw(directory)
    return try RemoveOpened(a, io, directory)
}

// IsMissing is whether code says that nothing has the name.
IsMissing(code: i64): bool {
    return code == i64(windows.ErrorFileNotFound) || code == i64(windows.ErrorPathNotFound)
}

// RemoveOpened removes an open directory with everything in it, or a link
// that is open as itself. Gives how many directories had to stay because
// their access lists shut out even their owner. They are then all that is
// left, in one directory of a random name below it. The caller closes the
// handle, which needs no particular access.
RemoveOpened(a: &Arena, io: Io, directory: uint): record.Error!int {
    user := try UserSid(a, io)
    descriptor := try ParseDescriptor(
        a,
        io,
        try a.Fmt("D:P(A;OICI;FA;;;{user})(A;OICI;FA;;;SY)", (user)),
    )
    defer FreeLocal(descriptor)
    var salt: [8]u8 = [0; 8]
    // Cleaning up goes on when io is cancelled.
    io.NoCancel().Random(mut salt) else {
        fail record.Failed(code: ErrorOperationAborted, op: "BCryptGenRandom")
    }
    var number: u64 = 0
    for b in salt {
        number = number << 8 | u64(b)
    }
    list := try a.Slice[u64]((ListBytes + ListSlack) / 8)
    // The last unit counts the passes.
    pool_name := try Wide(a, try a.Fmt("mk-{number:016x}0", (number)))
    var r := Removal(
        directory,
        descriptor,
        list: 0,
        pool_name: [0; NameUnits],
        entries: try LoadEntries(io),
        moved: 0,
        locked: 0,
        code: 0,
        op: "",
    )
    (mut r.pool_name).CopyFrom(pool_name[0..NameUnits])
    unsafe "r and list outlive the call, which waits for the pool thread" {
        r.list = raw.Addr(raw.DataMut(list))
        ran := runtime.Blocking(io.NoCancel(), raw.Addr(raw.OfMut(mut r)), RemoveAt) else { 0 }
        if ran == 0 {
            r.Note(ErrorOperationAborted, "RemoveDirectory")
        }
    }
    if r.code != 0 {
        fail record.Failed(code: r.code, op: r.op)
    }
    return r.locked
}

RemoveAt(removal: uint): uint {
    unsafe "removal is the address of the Removal in the frame that waits for this call" {
        (mut *raw.FromAddr[Removal](removal)).Run()
    }
    return removal
}

Removal.Run(mut self) {
    for pass in 0..Passes {
        if pass > 0 {
            unsafe "kernel32; this is a thread of the blocking pool" {
                windows.Sleep(PauseMs)
            }
            self.pool_name[NameUnits - 1] += 1
        }
        self.moved = 0
        self.locked = 0
        self.code = 0
        self.Pass()
        if self.code == 0 {
            return
        }
    }
}

// Note keeps the first failure of a pass.
Removal.Note(mut self, code: i64, op: str) {
    if self.code == 0 {
        self.code = code
        self.op = op
    }
}

// Pass removes what it can. What it cannot stays in the directory, and the
// next pass finds it there.
Removal.Pass(mut self) {
    root := self.Open(self.directory, &[], PoolAccess, IsDirectory | Synchronous, OpenIt)
    if root == 0 {
        return
    }
    defer CloseRaw(root)
    // An empty directory and a link go at once.
    code := Dispose(root)
    if code != ErrorDirNotEmpty {
        self.Note(code, "SetFileInformationByHandle")
        return
    }
    name := self.pool_name
    pool := self.Open(root, name[..], PoolAccess, IsDirectory | Synchronous, CreateNew)
    if pool == 0 {
        return
    }
    defer CloseRaw(pool)
    self.Empty(root, pool)
    var n := 0
    for n < self.moved {
        self.RemoveMoved(pool, n)
        n += 1
    }
    if self.locked == 0 {
        self.Note(Dispose(pool), "SetFileInformationByHandle")
        self.Note(Dispose(root), "SetFileInformationByHandle")
    }
}

// RemoveMoved empties and removes directory number n of the pool.
Removal.RemoveMoved(mut self, pool: uint, n: int) {
    var units: [NameUnits]u16 = [0; NameUnits]
    name := units[0..Digits(n, mut units)]
    unlocked := self.Unlock(pool, name)
    (handle: directory, status) := self.entries.Open(
        pool,
        name,
        PoolAccess,
        IsDirectory | Synchronous,
        OpenIt,
        0,
    )
    if status == 0 {
        code := self.code
        op := self.op
        self.Empty(directory, pool)
        left := Dispose(directory)
        CloseRaw(directory)
        if unlocked {
            self.Note(left, "SetFileInformationByHandle")
        } else {
            // Its access list decides what of it can go, and nothing failed.
            self.code = code
            self.op = op
            if left != 0 {
                self.locked += 1
            }
        }
        return
    }
    if status != StatusAccessDenied {
        self.Note(self.entries.Code(status), "NtCreateFile")
        return
    }
    // Its owner is shut out. It still goes when nothing is in it.
    entry := self.Open(pool, name, Cast[u32](windows.Delete), IsDirectory, OpenIt)
    if entry != 0 {
        if Dispose(entry) != 0 {
            self.locked += 1
        }
        CloseRaw(entry)
    }
}

// Unlock gives a directory of the pool the access list of this Removal, or
// gives false. Its owner may do so whatever the present list says, unless
// that has an entry for OWNER RIGHTS.
Removal.Unlock(&self, pool: uint, name: []u16): bool {
    (handle: entry, status) := self.entries.Open(
        pool,
        name,
        Cast[u32](windows.WriteDac),
        IsDirectory,
        OpenIt,
        0,
    )
    if status != 0 {
        return false
    }
    defer CloseRaw(entry)
    return SetAccess(entry, self.descriptor)
}

// Empty deletes each file and link of directory and moves each directory of
// it into the pool. A link to a directory counts as one, an empty one.
Removal.Empty(mut self, directory: uint, pool: uint) {
    var class := windows.FileFullDirectoryRestartInfo
    unsafe "kernel32; Windows ends each record within the list, which has room behind it for a whole one" {
        base := raw.FromAddr[u8](self.list)
        for {
            if windows.GetFileInformationByHandleEx(
                Address(directory),
                class,
                raw.PtrCast[u8, void](base),
                Cast[u32](ListBytes),
            ) == 0 {
                code := LastError()
                if code != i64(windows.ErrorNoMoreFiles) {
                    self.Note(code, "GetFileInformationByHandleEx")
                }
                return
            }
            class = windows.FileFullDirectoryInfo
            var at := base
            for {
                entry := raw.Read(raw.PtrCast[u8, windows.FileFullDirInfo](at))
                name := raw.Slice(
                    raw.PtrCast[u8, u16](raw.Offset(at, NameOffset)),
                    Cast[int](entry.file_name_length / 2),
                )
                self.TakeOut(
                    directory,
                    pool,
                    name,
                    entry.file_attributes & Cast[u32](windows.FileAttributeDirectory) != 0,
                )
                if entry.next_entry_offset == 0 {
                    break
                }
                at = raw.Offset(at, Cast[int](entry.next_entry_offset))
            }
        }
    }
}

// TakeOut takes one entry out of directory.
Removal.TakeOut(mut self, directory: uint, pool: uint, name: []u16, is_directory: bool) {
    if IsDots(name) || is_directory && Same(name, self.pool_name[..]) {
        return
    }
    entry := self.Open(
        directory,
        name,
        Cast[u32](windows.Delete),
        if is_directory { IsDirectory } else { IsNotDirectory },
        OpenIt,
    )
    if entry == 0 {
        return
    }
    if is_directory {
        status := self.entries.Move(entry, pool, self.moved)
        if status == 0 {
            self.moved += 1
        } else {
            self.Note(self.entries.Code(status), "NtSetInformationFile")
        }
    } else {
        self.Note(Dispose(entry), "SetFileInformationByHandle")
    }
    CloseRaw(entry)
}

// Open opens an entry or notes why it cannot, and then gives 0. A new one
// gets the access list of this Removal.
Removal.Open(
    mut self,
    parent: uint,
    name: []u16,
    access: u32,
    options: u32,
    how: u32,
): uint {
    (handle, status) := self.entries.Open(
        parent,
        name,
        access,
        options,
        how,
        if how == CreateNew { self.descriptor } else { 0 },
    )
    if status != 0 {
        self.Note(self.entries.Code(status), "NtCreateFile")
    }
    return handle
}

// IsDots is whether name is the directory itself or its parent.
IsDots(name: []u16): bool {
    return name.Len() > 0 && name.Len() < 3 && name[0] == 46 && name[name.Len() - 1] == 46
}

Same(x: []u16, y: []u16): bool {
    if x.Len() != y.Len() {
        return false
    }
    for i in 0..x.Len() {
        if x[i] != y[i] {
            return false
        }
    }
    return true
}
