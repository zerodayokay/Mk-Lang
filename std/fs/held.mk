// Why: between two uses of one path somebody else can put another directory
// there: by a rename, or by a link on the way that leads elsewhere. An answer
// about who reaches the path is then about a directory that the next use does
// not see.
//
// What: HeldDir (Open, MakePrivate, Path, Reach, Owner, Entry, Close) and
// HeldEntry.
//
// How: the directory is opened once, and everything after that asks the handle:
// its rights, its owner and the path that it has now. On Windows the handle is
// not shared for deleting, so the path stays its own until Close
// (std/sys/windows/private.mk).

import std.core
import std.rt

/// A directory that is held open, so that questions about it and work inside it
/// mean one and the same directory. HeldDir is linear: end it with Close. Like
/// File, it is Send but not Share.
///
/// On Windows, until Close, nobody can rename, delete or replace the directory
/// or rename one above it, this program included. What Path returns leads to it
/// all that time, unless Reach is Others. Files inside are made, renamed and
/// deleted as ever.
///
/// On Linux and macOS an open directory stops nobody. Where Reach is Movable,
/// others can rename something above it at any time, and Path can then lead
/// elsewhere. A program that goes on by the path must refuse Movable there.
export linear struct HeldDir {
    h: uint
    nosh: [0]Cell[u8]
}

/// Opens the directory p and holds it. Links are followed, once: what p leads to
/// later does not matter any more. NotFound when nothing is at p, NotDirectory
/// when it is not a directory. Denied where this user may not list it and, on
/// Windows, while somebody has it open to rename or delete it. One runtime call;
/// allocates nothing.
export HeldDir.Open(io: Io, p: str): Error!HeldDir {
    h := try Check(rt.HoldDir(io, p.AsBytes(), false))
    return HeldDir(h: Trunc[uint](h), nosh: [])
}

/// Creates the directory p as MakePrivateDir does, with the same failures, and
/// holds it. One runtime call; allocates nothing.
///
/// On Windows one step creates and opens it, so it is the new directory whatever
/// others do. On Linux and macOS it is opened right after, and refused with
/// Unsupported unless it is this user's and closed to others. Whoever may rename
/// something above p can only have put another private directory of the same user
/// there. Reach is Movable then.
export HeldDir.MakePrivate(io: Io, p: str): Error!HeldDir {
    h := try Check(rt.HoldDir(io, p.AsBytes(), true))
    return HeldDir(h: Trunc[uint](h), nosh: [])
}

/// The path that the directory has now, allocated in a, in the form of RealPath.
/// Use it, and not the path that was given to Open, for what is inside.
/// Utf8Error when it is not UTF-8. On Linux NotFound when the directory was
/// deleted. O(path); allocates the path in a.
export HeldDir.Path(&self, a: &Arena, io: Io): Error|OutOfMemory!str from a {
    return try HandlePath(a, io, self.h)
}

/// Who may read, change, delete or replace the directory, as ReachOf: by its own
/// rights, which the open directory tells, and by those of every directory above
/// the path that it has now. One runtime call, O(1) system calls for each
/// directory above it; allocates nothing.
///
/// On Windows Movable is about the time after Close.
export HeldDir.Reach(&self, io: Io): Error!Reach {
    return ReachFrom(try Check(rt.ReachOfHandle(io, self.h)))
}

/// Who owns the directory, as OwnerOf. One runtime call, O(1) system calls;
/// allocates nothing.
export HeldDir.Owner(&self, io: Io): Error!Owner {
    return OwnerFrom(try Check(rt.OwnerOfHandle(io, self.h)))
}

/// One entry of a held directory (HeldDir.Entry).
export struct HeldEntry {
    /// What the entry itself is: Kind.Link for a symbolic link or a junction.
    export kind: Kind
    /// Who owns the entry, for a link the link and not what it leads to.
    export owner: Owner
    /// Who may read, change, delete or replace the entry, by its own rights and
    /// by those of every directory above it.
    export reach: Reach
    /// How many names (hard links) the file has, in this directory and in any
    /// other of the drive: 1 for one that is only here, and for a directory. 0
    /// when the system does not tell.
    export names: int
}

/// What the entry name of the directory is, who owns it, who reaches it and how
/// many names it has. A link is not followed, and the answers are all about the
/// same entry. name is the name of one entry: InvalidPath for none, for . and ..,
/// and for one with a separator. On Windows also for one with a colon and for
/// one that Windows changes in a path, such as x. or NUL. NotFound when there is
/// no such entry. One runtime call, O(1) system calls for each directory above
/// the entry; allocates nothing.
///
/// A file that somebody else prepared, or a link that leads out of a private
/// directory, shows here. Its owner can still change it after the answer, so
/// refuse what is Another's or open to Others. With more than one name it is also
/// some other file, which a write here changes. What is this user's own, with one
/// name, stays as it is where nobody else may write, unless somebody opened it
/// before that was so and still has it open. So a program that takes over a
/// directory that was open to others copies what it needs into a private one.
export HeldDir.Entry(&self, io: Io, name: str): Error!HeldEntry {
    var w := core.IoWords(a: 0, b: 0, c: 0, d: 0)
    _ = try Check(rt.EntryAt(io, self.h, name.AsBytes(), mut w))
    return HeldEntry(
        kind: KindOf(Trunc[u32](w.a)),
        owner: OwnerFrom(w.b),
        reach: ReachFrom(w.c),
        names: Cast[int](w.d),
    )
}

/// Lets go of the directory. It ignores every error and cannot be cancelled, so
/// it takes no Io and cannot fail. O(1); allocates nothing.
export HeldDir.Close(self) {
    HeldDir(h, ..) := self
    rt.Abandon(h)
}
