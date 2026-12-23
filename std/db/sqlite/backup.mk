// Why: copying the file of a database in use gives a torn copy, and one long
// copy under a lock stops every writer. SQLite's online backup copies a few
// pages at a time, but leaves an unfinished file behind when it stops.
//
// What: Db.BackupTo, BackupOptions and DefaultBackupOptions.
//
// How: the pages go to a temporary file beside the destination (fs.StageAtomic)
// through the source's own file layer. Each step runs as one job under the
// source's connection lock, which is free between steps. The stage flushes the
// finished file and renames it, or removes it.

import c.sqlite3
import std.core
import std.fs
import std.raw
import std.runtime

/// Limits of a Db.BackupTo. Start from DefaultBackupOptions and change the
/// fields you need. A struct literal does not compile outside std.
export struct BackupOptions {
    /// The most pages one step copies, at least 1. Other tasks use the
    /// connection, and other connections write, between two steps. A cancel
    /// waits for the running step.
    export step_pages: i32
    /// How often the copy may begin again because another connection changed
    /// the database, at least 0. One more change fails with Busy.
    export max_restarts: int
    sealed: u8
}

/// 256 pages a step, which is 1 MiB at SQLite's default page size, and 16
/// restarts.
export const DefaultBackupOptions: BackupOptions = BackupOptions(
    step_pages: 256,
    max_restarts: 16,
    ..zero
)

const MainDb: str = "main\u{0}"

struct BackupJobArgs {
    io: Io
    // The source connection and its open sqlite3_backup.
    h_addr: uint
    b_addr: uint
    pages: i32
    // Pages at the front of the source that the copy holds after the step.
    copied: i32
    rc: i32
}

BackupStepJob(var args: BackupJobArgs): BackupJobArgs {
    slot := PushCallIo(args.io)
    unsafe "h_addr and b_addr are an open connection and its backup, under the connection lock" {
        // Once a busy timeout has run out, SQLite does not wait again before the next statement,
        // and a step is none. Preparing an empty one starts the count anew.
        var stmt := raw.Null[sqlite3.Sqlite3Stmt]()
        _ = sqlite3.sqlite3_prepare_v2(
            raw.FromAddr[sqlite3.Sqlite3](args.h_addr),
            raw.StrData(MainDb),
            0,
            raw.OfMut(mut stmt),
            raw.Null[*u8](),
        )
        b := raw.FromAddr[sqlite3.Sqlite3Backup](args.b_addr)
        args.rc = sqlite3.sqlite3_backup_step(b, args.pages)
        args.copied = sqlite3.sqlite3_backup_pagecount(b) - sqlite3.sqlite3_backup_remaining(b)
    }
    PopCallIo(slot)
    return args
}

BackupFinishJob(var args: BackupJobArgs): BackupJobArgs {
    slot := PushCallIo(args.io)
    unsafe "b_addr is an open backup whose source lock is held" {
        args.rc = sqlite3.sqlite3_backup_finish(raw.FromAddr[sqlite3.Sqlite3Backup](args.b_addr))
    }
    PopCallIo(slot)
    return args
}

/// Copies the main database, as it is at one moment, into a new file at path.
/// Other connections and other tasks on this Db go on reading and writing while
/// it runs. The file appears at path only when it is complete and flushed. On
/// any failure nothing is left at path, and the temporary file is removed. A
/// process that ends midway leaves a file in path's directory whose name ends in
/// tmp- and 16 hexadecimal digits, never one at path. The copy keeps the source's page size, journal
/// mode WAL, application id and user version.
///
/// Fails with fs.Exists when something is at path or at path with -wal, -shm or
/// -journal after it, which SQLite would read as part of the copy. BackupTo looks
/// before the copy and once more after it, but the flush and the rename follow
/// that, so keep others from creating these files meanwhile. Fails with
/// fs.Unsupported when the source's file layer does not write to the disk of io,
/// as SQLite's memdb; Misuse for options out of range; Busy when this connection has written in a
/// transaction that is still open, when another connection keeps the file
/// locked past the busy timeout, or after max_restarts restarts; and Canceled in
/// a cancelled scope, at the next step. A change by another connection
/// restarts the copy at its next step. A change through this Db does
/// not. Other failures are sqlite's code or the file system's error.
///
/// Work on the source is O(pages) for each start. a holds the paths. On Linux
/// and macOS the file's mode is 0o600.
export Db.BackupTo(
    &self,
    a: &Arena,
    io: Io,
    path: str,
    opts: &BackupOptions,
): Error|fs.Error!void {
    if opts.step_pages < 1 || opts.max_restarts < 0 {
        fail Misuse
    }
    try MustBeFree(a, io, path)
    var no_buffer: [0]u8 = []
    stage := try fs.StageAtomic(a, io, path, mut no_buffer)
    onerr stage.Abandon()
    var pages: i32 = 0
    {
        copy := try OpenWith(a, io, stage.TempPath(), sqlite3.SqliteOpenReadwrite, self.VfsName())
        defer copy.Close()
        // The stage flushes the file once and removes it on failure, so the copy needs neither
        // a journal nor flushes of its own.
        try copy.Exec(io, "PRAGMA journal_mode = OFF; PRAGMA synchronous = OFF")
        pages = try self.CopyPages(io, &copy, opts)
    }
    if !(try HoldsPages(io, stage.TempPath(), pages)) {
        fail fs.Unsupported
    }
    try MustBeFree(a, io, path)
    match stage.Commit() {
        .Published {}
        .Failed(cause) { fail cause }
        .Unconfirmed(cause) {
            // A directory that cannot be flushed: some Windows directories refuse it, and
            // fs.WriteAtomic does not ask there. Elsewhere the new name may not survive.
            if !core.IsNative(io) || Target.os != core.Os.Windows {
                fs.Remove(io.NoCancel(), path) else {}
                fail cause
            }
        }
    }
}

// MustBeFree fails with fs.Exists when something, be it a link to nothing, is at
// path or at a name beside it that SQLite reads together with path.
MustBeFree(a: &Arena, io: Io, path: str): fs.Error|OutOfMemory!void {
    for tail in ["", "-wal", "-shm", "-journal"] {
        name := try a.Fmt("{path}{tail}", (path, tail))
        _ = fs.StatLink(io, name) else e {
            match e {
                fs.NotFound { continue }
                _ { fail e }
            }
        }
        fail fs.Exists
    }
}

// HoldsPages reports whether the file at path is a database of that many pages.
// Through a file layer that keeps its files elsewhere the pages do not get there.
// It asks the file and not SQLite, which would open a write-ahead log beside a
// copy in WAL mode.
HoldsPages(io: Io, path: str, pages: i32): fs.Error!bool {
    f := try fs.Open(io, path)
    defer f.Abandon()
    // The page size is big-endian at byte 16 of the header, and 1 means 65,536.
    var size: [2]u8 = [0; 2]
    n := try f.ReadAt(io, 16, mut size)
    page := (i64(size[0]) << 8) | i64(size[1])
    return n == 2 && (try f.Size(io)) == i64(pages) * (if page == 1 { 65_536 } else { page })
}

// Db.VfsName is the address of the NUL-terminated name of the file layer that
// self's main database uses, which lives as long as the layer's registration.
Db.VfsName(&self): uint {
    g := self.Hold(self.io)
    var vfs := raw.Null[sqlite3.Sqlite3Vfs]()
    var name: uint = 0
    unsafe "self.h is open and under the connection lock; the call writes one pointer to vfs" {
        _ = sqlite3.sqlite3_file_control(
            self.h,
            raw.StrData(MainDb),
            sqlite3.SqliteFcntlVfsPointer,
            raw.PtrCast[*sqlite3.Sqlite3Vfs, void](raw.OfMut(mut vfs)),
        )
        if !raw.IsNull(vfs) {
            name = raw.Addr((*vfs).z_name)
        }
    }
    g.Unlock()
    return name
}

// Db.CopyPages copies self's main database into copy's, a step at a time, and
// returns the copy's number of pages.
Db.CopyPages(&self, io: Io, copy: &Db, opts: &BackupOptions): Error!i32 {
    var b_addr: uint = 0
    {
        g := try self.Lock(io)
        unsafe "both connections are open, self under its lock and copy used by nobody else" {
            b := sqlite3.sqlite3_backup_init(
                copy.h,
                raw.StrData(MainDb),
                self.h,
                raw.StrData(MainDb),
            )
            if raw.IsNull(b) {
                rc := Code(copy.h, CodeError)
                g.Unlock()
                fail Fail(rc)
            }
            b_addr = raw.Addr(b)
        }
        g.Unlock()
    }
    defer self.FinishBackup(b_addr)
    var copied: i32 = 0
    var restarts := 0
    for {
        g := try self.Lock(io)
        args := BackupJobArgs(
            io,
            h_addr: raw.Addr(self.h),
            b_addr,
            pages: opts.step_pages,
            copied: 0,
            rc: 0,
        )
        res := runtime.Blocking(io, args, BackupStepJob) else e {
            g.Unlock()
            fail e
        }
        g.Unlock()
        if res.rc == sqlite3.SqliteDone {
            // SQLite writes one page for a source that has none.
            return if res.copied > 0 { res.copied } else { 1 }
        }
        if res.rc != sqlite3.SqliteOk {
            fail Fail(res.rc)
        }
        // A step that did not get further began at the first page again.
        if res.copied <= copied {
            restarts += 1
            if restarts > opts.max_restarts {
                fail Busy
            }
        }
        copied = res.copied
        // The lock is free: a task that waits for it goes first.
        try io.Yield()
    }
}

// Db.FinishBackup ends the backup at b_addr. The copy's own errors have been
// reported by the steps.
Db.FinishBackup(&self, b_addr: uint) {
    io := self.io.NoCancel()
    g := self.Hold(io)
    args := BackupJobArgs(io, h_addr: raw.Addr(self.h), b_addr, pages: 0, copied: 0, rc: 0)
    if core.IsNative(io) {
        _ = runtime.Blocking(io, args, BackupFinishJob) else {
            BackupFinishJob(args)
        }
    } else {
        _ = BackupFinishJob(args)
    }
    g.Unlock()
}
