// Why: a program that looks at a file and then replaces it can destroy what
// another program saved in between, without either of them noticing.
//
// What: StagedFile.CommitOver and its OverResult.
//
// How: on Windows the earlier file is held while the caller looks at it, so
// nobody can write or replace it, and rt.Supersede then moves it aside, lets
// the new file take the name and deletes it. Elsewhere nobody can hold a file:
// there the two change places in one step, and the caller looks at what came
// out before it is deleted. On both ways no step replaces a file, so what was
// not looked at is always still there under one of the two names.

import std.core
import std.rt

/// The outcome of a consuming CommitOver. The new file is at path after
/// Published, Unconfirmed and a Left that says so, and gone after the others.
export enum OverResult {
    /// path has the new file, and the earlier one is deleted.
    Published
    /// As Published, but the sync of the directory failed.
    Unconfirmed(cause: Error)
    /// The check said no. path and aside are as they were.
    Refused
    /// path and aside are as they were, for this reason.
    Failed(cause: Error)
    /// Two files are left, and the caller has to say so.
    ///
    /// published: path has the new file, and aside the one that was at path.
    /// Without a cause the check refused that one, so another program saved it
    /// after the first look. With a cause it could not be checked or deleted.
    ///
    /// Not published: aside has the earlier file. After Exists another program
    /// put something at path at the last moment, and no step of this one touched
    /// it. After another cause nothing could take the name.
    Left(published: bool, cause: ?Error)
}

/// As Commit, but replaces only a file that check allows, and never destroys
/// one that check did not see. check gets the path at which to read the file
/// that would be deleted, which is path or aside. It may run twice.
///
/// aside is a free name in the directory of path. The earlier file has it for a
/// moment, also when the process ends there, and keeps it after Left. So choose
/// a name that tells the user what it is, and look for it at the next start.
/// Then compare what the two names hold: aside can also have the new file.
/// Failed(Exists) when something is there already, and Failed(NotFound) when
/// nothing is at path, where CommitNew is the call.
///
/// On Windows nobody can write, replace or remove the earlier file from the
/// check to the end, and only a program that lets others delete the file can
/// open it to read. Failed(Denied) when it is read-only, open for writing
/// elsewhere, or open by a reader that does not let others delete it. Between
/// two renames path names nothing, so a program that opens it just then finds
/// no file. That takes a fraction of a millisecond, and longer on a busy
/// machine. A link at path is Failed(Unsupported).
///
/// Elsewhere path always names a whole file. A program that still has the
/// earlier file open can write to it unnoticed until it is deleted, and a link
/// at path is replaced itself. Failed(Unsupported) when the file system cannot
/// do the step: FAT on Windows, some network and stacked ones on Linux.
///
/// O(pending bytes) plus the syncs, both checks and some renames. Allocates
/// nothing.
export StagedFile.CommitOver(self, aside: str, const check: fn(str): Error!bool): OverResult {
    (ready, fault) := Complete(self)
    if e := fault {
        return OverResult.Failed(cause: e)
    }
    if Target.os == core.Os.Windows && core.IsNative(ready.io) {
        return ready.Supersede(aside, check)
    }
    return ready.Exchange(aside, check)
}

ReadyFile.Miss(&self, end: OverResult): OverResult {
    Remove(self.io.NoCancel(), self.temp) else {}
    return end
}

// Supersede is CommitOver where files can be held.
ReadyFile.Supersede(&self, aside: str, const check: fn(str): Error!bool): OverResult {
    mode := core.IoOpenOptions | core.IoOpenRead | core.IoOpenHeld
    earlier := OpenHandle(self.io, self.path, mode) else e {
        return self.Miss(OverResult.Failed(cause: e))
    }
    allowed := check(self.path) else e {
        NewFile(earlier).Abandon()
        return self.Miss(OverResult.Failed(cause: e))
    }
    if !allowed {
        NewFile(earlier).Abandon()
        return self.Miss(OverResult.Refused)
    }
    fresh := OpenHandle(self.io, self.temp, mode) else e {
        NewFile(earlier).Abandon()
        return self.Miss(OverResult.Failed(cause: e))
    }
    r := rt.Supersede(self.io, earlier, fresh, aside.AsBytes(), self.path.AsBytes())
    // The earlier file leaves the directory with its handle.
    NewFile(earlier).Abandon()
    NewFile(fresh).Abandon()
    _ = Check(r) else e {
        if r.value == core.IoSupersedeNothing {
            return self.Miss(OverResult.Failed(cause: e))
        }
        if r.value == core.IoSupersedeDone {
            return OverResult.Left(published: true, cause: some(e))
        }
        return self.Miss(OverResult.Left(published: false, cause: some(e)))
    }
    SyncDir(self.io.NoCancel(), self.dir) else e return OverResult.Unconfirmed(cause: e)
    return OverResult.Published
}

// Exchange is CommitOver where two files can change places in one step.
ReadyFile.Exchange(&self, aside: str, const check: fn(str): Error!bool): OverResult {
    allowed := check(self.path) else e return self.Miss(OverResult.Failed(cause: e))
    if !allowed {
        return self.Miss(OverResult.Refused)
    }
    RenameNew(self.io, self.temp, aside) else e return self.Miss(OverResult.Failed(cause: e))
    io := self.io.NoCancel()
    _ = Check(rt.Exchange(io, aside.AsBytes(), self.path.AsBytes())) else e {
        // The new file is still the one at aside.
        Remove(io, aside) else {}
        return OverResult.Failed(cause: e)
    }
    is_same := check(aside) else e return OverResult.Left(published: true, cause: some(e))
    if !is_same {
        return OverResult.Left(published: true, cause: none)
    }
    // The new name is durable before the earlier file goes.
    SyncDir(io, self.dir) else e return OverResult.Left(published: true, cause: some(e))
    Remove(io, aside) else e return OverResult.Left(published: true, cause: some(e))
    return OverResult.Published
}
