// Why: a confined program needs an identity of its own. Without one, no file
// can be given to it and withheld from everything else the user runs.
//
// What: AppContainer with RegisterAppContainer, DeriveAppContainer and
// RemoveAppContainer, AppContainer.Folder, and AppContainer.CreateDirectory
// with its Grant and RemoveContainerDirectory.
//
// How: a profile belongs to the current user and is found again by its name
// alone, so a run that was killed leaves nothing that its successor cannot
// clear. A directory gets its whole access list as it is created. The
// program in a container owns what it creates, so removing that treats every
// entry as hostile.

import confine
import src.confine.record
import std.ascii

const MaxContainerName: int = 64
const MaxPathBytes: int = 32000
const ErrorAccessDenied: i64 = 5

/// A per-user Windows AppContainer identity: a name and the SID that Windows
/// derives from it. It owns no handle. The profile it names lives until
/// RemoveAppContainer, also after this process has ended.
export plain view struct AppContainer {
    name: str
    sid: str
    residue: bool
}

/// The name it was registered under.
export AppContainer.Name(&self): str from self.name {
    return self.name
}

/// The SID in text form, S-1-15-2-... The same name gives the same SID on
/// every machine.
export AppContainer.Sid(&self): str from self.sid {
    return self.sid
}

/// Whether RegisterAppContainer found something of an earlier program that
/// it could not remove. RemoveAppContainer says so with OsFailed and code 5,
/// and tells there why another name is better then. Always false after
/// DeriveAppContainer, which does not look.
export AppContainer.HasResidue(&self): bool {
    return self.residue
}

/// What a container may do in a directory made for it.
export enum Grant {
    /// List the directory, read its files and run its programs.
    Read
    /// Also create, change and delete whatever is below the directory.
    Modify
}

/// Registers a fresh profile of name for the current user. A profile that
/// already has the name is removed first with its folder and everything a
/// container stored there, so this also clears one that this program has
/// used and recovers one that a killed process left behind, whatever the
/// program in it did to its folder. HasResidue says when something of it had
/// to stay. The SID and every grant to it stay the same. Windows does not
/// refuse while a program still runs in the container, so end it first.
/// Needs no elevation.
///
/// Removing what a program left can take as long as the program took to make
/// it, and cancelling io does not stop that.
///
/// Of its profile the container can write to the folder only. The registry
/// keys that Windows makes with it are deleted at once, since a program could
/// lock one and so keep the name from ever being registered again.
///
/// name is 1 to 64 letters, digits, dots, hyphens and spaces, with a letter
/// or digit at both ends, else InvalidRule. Names that differ only in case
/// are one name: registering "Job-A" removes "job-a". Start it with a name
/// that is yours: a profile of another program with the same name would be
/// removed. An underscore is refused because the names of installed packages
/// hold one. OsFailed when Windows refuses. The result lives in a.
export RegisterAppContainer(a: &Arena, io: Io, name: str): Error!AppContainer from a {
    try Current.Require(Facility.AppContainer)
    try CheckContainerName(name)
    held := try a.Dup(name)
    locked := confine.Unregister(a, io, held) else e fail Lift(e)
    sid := confine.Register(a, io, held) else e fail Lift(e)
    return Registered(held, sid, locked)
}

// Registered is a container after locked directories had to stay.
Registered(name: str, sid: str, locked: int): AppContainer from name, sid {
    return AppContainer(name, sid, residue: locked > 0)
}

/// The identity of name without registering anything: for a profile that is
/// registered already, or to look at the SID. A name with no profile still
/// has a SID, but Run then fails. Errors as RegisterAppContainer.
export DeriveAppContainer(a: &Arena, io: Io, name: str): Error!AppContainer from a {
    try Current.Require(Facility.AppContainer)
    try CheckContainerName(name)
    held := try a.Dup(name)
    sid := confine.Derive(a, io, held) else e fail Lift(e)
    return AppContainer(name: held, sid, residue: false)
}

/// Removes the profile of name, with its folder and everything in it. No
/// such profile is success. Directories made with CreateDirectory stay, and
/// are the caller's to remove with RemoveContainerDirectory.
///
/// Takes as long as RegisterAppContainer does, with the same errors.
/// OsFailed with code 5 also when the program left a directory that shuts
/// out even its owner. The profile and everything else are gone then. Only
/// an elevated process that takes ownership can remove the rest.
///
/// The name can be registered again, but use another one. A later program in
/// this container cannot list what stayed, yet one that knows the number of
/// a file in it can open that by its number, and so read what the earlier
/// program left for it.
export RemoveAppContainer(a: &Arena, io: Io, name: str): Error!void {
    try Current.Require(Facility.AppContainer)
    try CheckContainerName(name)
    locked := confine.Unregister(a, io, name) else e fail Lift(e)
    try CheckLocked(locked)
}

/// The folder that Windows keeps for the container and that its program can
/// write to without any grant, called AC inside the folder of the profile. The
/// path is the one Windows gives when it is asked, not one made from the name
/// or from this process's environment. The program finds it in LOCALAPPDATA,
/// with its TEMP inside, only when its command sets LOCALAPPDATA to this
/// user's own. It can write there in any case. Nothing in it can be trusted,
/// links included.
///
/// None when the current user has no profile of this name, as before
/// RegisterAppContainer and after RemoveAppContainer. The path does not say
/// that the folder still exists. OsFailed when Windows refuses. The result
/// lives in a.
export AppContainer.Folder(&self, a: &Arena, io: Io): Error!?str from a {
    try Current.Require(Facility.AppContainer)
    return confine.Folder(a, io, self.sid) else e fail Lift(e)
}

/// Creates the directory path for this container. Only the current user, the
/// system and the container can open it, and by default what is created in it
/// later. The container decides who may open what it creates itself, so it
/// can open such a file to everyone. Nothing is inherited from the parent,
/// and nothing that exists is changed: a path that exists already is
/// OsFailed with code 183. A file moved in keeps the access list it had, so
/// write or copy files instead.
///
/// path starts with a drive, as in C:\, and names a directory below its
/// root. InvalidRule for any other form, for a part that is . or .. or ends
/// in a dot or a space, and when a parent is a junction, a symbolic link or
/// a mounted folder. RemoveContainerDirectory takes the same paths, so what
/// is made here can be removed. Where a parent can be a link, give the path
/// that fs.RealPath finds for it.
///
/// The container can never delete or rename the directory itself, nor change
/// who may open it. What it leaves in a Modify directory is untrusted, links
/// included.
export AppContainer.CreateDirectory(
    &self,
    a: &Arena,
    io: Io,
    path: str,
    grant: Grant,
): Error!void {
    try Current.Require(Facility.AppContainer)
    place := try PlaceOf(a, path)
    modify := match grant {
        .Read { false }
        .Modify { true }
    }
    confine.CreateDirectory(a, io, &place, self.sid, modify) else e fail LiftRefusal(e)
}

/// Removes a directory made with CreateDirectory and everything in it.
/// Nothing outside it changes: a link is removed and never followed. Unlike
/// fs.RemoveAll it also removes what the program in the container locked with
/// an access list and what it nested too deeply for a path. Nothing at path
/// is success.
///
/// InvalidRule when path is refused, and then nothing has changed. That is
/// so for each form that CreateDirectory refuses, when path names no
/// directory or a link, and when the directory does not have exactly the
/// owner and the access list that CreateDirectory gives. The list is read
/// from the opened directory, and that one is removed whatever path names by
/// then. A program in the container cannot change the list. If another
/// program did, restore it or remove the directory by other means. A program
/// can turn an empty Modify directory into a link. fs.Remove then removes
/// the link and nothing behind it.
///
/// OsFailed with code 5 when a directory stays that shuts out even its
/// owner. Everything else is gone then, and only an elevated process that
/// takes ownership can remove the rest. The same code means that something
/// in it is still in use. Waits a fifth of a second for that to end.
///
/// End the program first, as Run does before it returns. Removing what it
/// left can take as long as it took to make it, and a program that still
/// writes there can keep this call busy without end. Cancelling io does not
/// stop it.
export RemoveContainerDirectory(a: &Arena, io: Io, path: str): Error!void {
    try Current.Require(Facility.AppContainer)
    place := try PlaceOf(a, path)
    locked := confine.RemoveGranted(a, io, &place) else e fail LiftRefusal(e)
    try CheckLocked(locked)
}

// PlaceOf reads path as Windows would. It refuses what Windows would read
// as another path than it says, and what is no directory below a drive.
PlaceOf(a: &Arena, path: str): InvalidRule|OutOfMemory!record.Place from a {
    if !StartsWithDrive(path) {
        fail InvalidRule(reason: "a directory path must start with a drive, as in C:\\")
    }
    if path.Has("\0") || path[2..].Has(":") || path.Len() > MaxPathBytes {
        fail InvalidRule(reason: "a directory path holds a NUL or a second colon, or is too long")
    }
    var below := ""
    for part in (try path[3..].Replace(a, "/", "\\")).Split("\\") {
        if part.EndsWith(".") || part.EndsWith(" ") {
            fail InvalidRule(reason: "a part of a directory path ends in a dot or a space")
        }
        if part != "" {
            below = if below == "" { part } else { try a.Fmt("{below}\\{part}", (below, part)) }
        }
    }
    if below == "" {
        fail InvalidRule(reason: "a directory path must not be the root of a drive")
    }
    return record.Place(drive: try a.Fmt("{d}:\\", (d: path[0..1])), below)
}

// CheckLocked is the answer for directories that had to stay.
CheckLocked(locked: int): OsFailed!void {
    if locked > 0 {
        fail OsFailed(code: ErrorAccessDenied, op: "RemoveDirectory")
    }
}

CheckContainerName(name: str): InvalidRule!void {
    b := name.AsBytes()
    if b.Len() == 0 || b.Len() > MaxContainerName {
        fail InvalidRule(reason: "container name must be 1 to 64 characters")
    }
    for c in b {
        if !IsAlphanumeric(c) && c != b'.' && c != b'-' && c != b' ' {
            fail InvalidRule(reason: "container name holds a character Windows reserves")
        }
    }
    if !IsAlphanumeric(b[0]) || !IsAlphanumeric(b[b.Len() - 1]) {
        fail InvalidRule(reason: "container name must start and end with a letter or digit")
    }
}

IsAlphanumeric(c: u8): bool {
    return ascii.IsAlpha(c) || ascii.IsDigit(c)
}

// Lift is an error of the confine modules as this Kit reports it.
Lift(e: record.Error): Error {
    return match e {
        record.Failed(code, op) { OsFailed(code, op) }
        OutOfMemory { OutOfMemory }
    }
}

// LiftRefusal is Lift for an operation that can also refuse a path.
LiftRefusal(e: record.Error | record.Refused): Error {
    return match e {
        record.Refused(reason) { InvalidRule(reason) }
        record.Failed(code, op) { OsFailed(code, op) }
        OutOfMemory { OutOfMemory }
    }
}
