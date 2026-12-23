// Why: what a program keeps for one person must not be open to every other
// account of the machine, and a plain directory often is: on Windows it takes
// the rights of the drive it is on.
//
// What: MakePrivateDir, Reach, ReachOf, Owner, OwnerOf and File.Owner.
//
// How: one std.rt call each. The rights are given in the step that makes the
// directory, so there is no moment at which it is open.

import std.core
import std.rt

/// Who reaches a file or directory (ReachOf). The system and administrators
/// reach everything and are not counted.
export enum Reach {
    /// Nobody but the user this program runs as.
    Private
    /// Nobody else opens it, but others may rename or replace a directory
    /// above it, and so put something else at its path.
    Movable
    /// Others may read or change it.
    Others
    /// The system does not tell, as on a network share, or does not let this
    /// user see it.
    Unknown
}

/// Creates the directory p for the user this program runs as. No other account
/// but the system and administrators can read, change or delete it or what is
/// created inside, not even for a moment, whatever p's parent allows.
///
/// Exists when anything is at p, a directory included. Unsupported, with
/// nothing left at p, on a file system that keeps no rights, as exFAT, and
/// where another system decides too who gets in: on a network share, and under
/// Linux on a drive of Windows. macOS is not asked for either. NotFound when
/// the parent does not exist. One runtime call; allocates nothing.
///
/// On Windows everything created inside inherits these rights, but a file that
/// is moved in keeps the ones it had. A program that the same user starts as an
/// administrator, or not as one, has access too. On Linux and macOS the mode is
/// 0o700 whatever the umask, and nobody else passes the directory. What macOS
/// adds to p from an access list of its parent stays.
///
/// p can still be moved away by whoever may rename a directory above it
/// (Reach.Movable).
export MakePrivateDir(io: Io, p: str): Error!void {
    _ = try Check(rt.MakePrivateDir(io, p.AsBytes()))
}

/// Who may read, change, delete or replace what is at p, by its own rights and
/// by those of every directory above it. NotFound when nothing is at p. One
/// runtime call, O(1) system calls for each directory above p; allocates
/// nothing.
///
/// Symbolic links and junctions are followed first, and the answer is about
/// the path that RealPath gives. It does not tell who may replace a link on the
/// way and so lead p to something else, and whoever may rename something above p
/// can do it between this answer and the next use of p. Where that matters, open
/// the directory with HeldDir and ask that.
///
/// The answer errs towards Others: on Windows an entry that denies something is
/// not counted, on Linux and macOS a group counts even if nobody else is in it.
/// macOS access lists are not looked at. A file system without rights, as
/// exFAT on Windows, is open to Others. On Linux the answer is never Private or
/// Movable where owners and modes are not all that counts, as on a network share
/// or on a drive of Windows. Under std.sim it is always Unknown.
export ReachOf(io: Io, p: str): Error!Reach {
    return ReachFrom(try Check(rt.ReachOf(io, p.AsBytes())))
}

// ReachFrom is the Reach for a core.IoReach*.
ReachFrom(r: i64): Reach {
    return if r == core.IoReachPrivate {
        Reach.Private
    } else if r == core.IoReachMovable {
        Reach.Movable
    } else if r == core.IoReachOthers {
        Reach.Others
    } else {
        Reach.Unknown
    }
}

/// Who owns a file or directory (OwnerOf). An owner can always give access to
/// it and take it away.
export enum Owner {
    /// The user this program runs as or the system. On Windows also the group
    /// of the administrators and TrustedInstaller, which owns Windows' files.
    Own
    /// Another account, also that of a single administrator.
    Another
    /// The system does not tell, as on a network share, or does not let this
    /// user see it.
    Unknown
}

/// Who owns the file or directory at p. Links are followed first, as by
/// ReachOf. NotFound when nothing is at p. One runtime call, O(1) system calls;
/// allocates nothing.
///
/// Where a private directory is Movable, somebody else can put one of their
/// own at its path, with rights that let this user in. OwnerOf tells the two
/// apart, for the moment of the look. HeldDir and File.Owner answer for what a
/// program has open, which nobody can exchange. ReachOf answers Others whenever this is
/// Another. Under std.sim it is always Unknown.
export OwnerOf(io: Io, p: str): Error!Owner {
    return OwnerFrom(try Check(rt.OwnerOf(io, p.AsBytes())))
}

/// Who owns the open file, as OwnerOf, whatever is at its path by now. One
/// runtime call, O(1) system calls; allocates nothing.
///
/// A file that somebody else prepared can be in a directory that is private
/// today: from before it was, or moved there. Its owner can open it again at any
/// time.
export File.Owner(&self, io: Io): Error!Owner {
    return OwnerFrom(try Check(rt.OwnerOfHandle(io, self.cur.h)))
}

// OwnerFrom is the Owner for a core.IoOwner*.
OwnerFrom(r: i64): Owner {
    return if r == core.IoOwnerOwn {
        Owner.Own
    } else if r == core.IoOwnerAnother {
        Owner.Another
    } else {
        Owner.Unknown
    }
}
