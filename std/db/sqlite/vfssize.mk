// Why: SQLite asks for the database file's size at the start of every read transaction whose WAL holds no
// frames, so a read-mostly server paid one stat system call per query for a number only this process changes:
// the VFS's locks and WAL index live in process memory (vfs.mk, shm.mk), so no other process may share a
// database it has open.
//
// What: the size cache of an Inode (CachedSize, StoreSize, GrowSize, SetSize, ForgetSize, ForgetPathSize),
// which FFileSize answers from once it has asked the Io.
//
// How: size, size_known and size_gen live in the Inode, shared by every File open on the path in its world,
// and are only touched under the Inode's lock word. Every change made through the VFS updates or forgets the
// size and bumps size_gen: a write that ends past it grows it, a truncate sets it, an open that truncates and
// a delete forget it. A size read from the Io is stored only when size_gen has not moved since the read began,
// so a change that raced with the read is never overwritten by the older answer. A Sim restart is a new world,
// with new Inodes, so a size never outlives a simulated power cut. An Inode is freed when its last File
// closes, and SQLite closes a journal before deleting it and holds its locks while it truncates one on open,
// so the forget on open and on delete only matter if a second File keeps the Inode alive across them; they
// are kept so that case reads the file again instead of trusting an old size.

import std.core
import std.raw
import std.rt

// CachedSize is n's cached size, whether it is known, and the generation it was read at (at).
CachedSize(n: *Inode): (known: bool, size: i64, at: u64) {
    rt.Lock(InodeLockWord(n))
    var known := false
    var size: i64 = 0
    var at: u64 = 0
    unsafe "n is a live Inode and its lock word is held" {
        known = (*n).size_known
        size = (*n).size
        at = (*n).size_gen
    }
    rt.Unlock(InodeLockWord(n))
    return (known, size, at)
}

// StoreSize records size, read from the Io, unless a change bumped n's generation since at.
StoreSize(n: *Inode, at: u64, size: i64) {
    rt.Lock(InodeLockWord(n))
    unsafe "n is a live Inode and its lock word is held" {
        if (*n).size_gen == at {
            (*n).size = size
            (*n).size_known = true
        }
    }
    rt.Unlock(InodeLockWord(n))
}

// GrowSize records a write through the VFS that ended at end.
GrowSize(n: *Inode, end: i64) {
    rt.Lock(InodeLockWord(n))
    unsafe "n is a live Inode and its lock word is held" {
        (*n).size_gen += 1
        if (*n).size_known && end > (*n).size {
            (*n).size = end
        }
    }
    rt.Unlock(InodeLockWord(n))
}

// SetSize records a truncate through the VFS to size.
SetSize(n: *Inode, size: i64) {
    rt.Lock(InodeLockWord(n))
    unsafe "n is a live Inode and its lock word is held" {
        (*n).size_gen += 1
        (*n).size = size
        (*n).size_known = true
    }
    rt.Unlock(InodeLockWord(n))
}

// ForgetSize drops n's cached size (the file was truncated on open or removed).
ForgetSize(n: *Inode) {
    rt.Lock(InodeLockWord(n))
    unsafe "n is a live Inode and its lock word is held" {
        (*n).size_gen += 1
        (*n).size_known = false
    }
    rt.Unlock(InodeLockWord(n))
}

// ForgetPathSize drops the cached size of the Inode open on (WorldKey(io), p[0..len]), if one is.
ForgetPathSize(io: Io, p: *u8, len: int) {
    (table: wt, flags: wf) := WorldKey(io)
    win := Target.os == core.Os.Windows && core.IsNative(io)
    rt.Lock(&State.inodes_lock)
    unsafe "State.inodes_lock is held, so no Inode in the table is freed meanwhile; p holds len bytes" {
        var a := State.inodes.Load()
        for a != 0 {
            n := raw.FromAddr[Inode](a)
            if (*n).world_table == wt && (*n).world_flags == wf && SameName(
                raw.Slice(InodeName(n), (*n).len),
                raw.Slice(p, len),
                win,
            ) {
                ForgetSize(n)
                break
            }
            a = raw.Addr((*n).next)
        }
    }
    rt.Unlock(&State.inodes_lock)
}
