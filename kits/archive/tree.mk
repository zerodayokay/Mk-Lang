// Why: validating one path at a time cannot establish that a whole tree
// is complete. In particular, ZIP reports file types at the very end.
// What: create from a stable source tree and extract to a fresh directory.
// How: create each new component exclusively and close files before moving
// on. A rejected stream triggers cleanup of only the root this call made.

import std.fs
import std.time

/// Filesystem operations can also report a standard file error.
export type TreeError = Error | fs.Error

/// Ignore recorded metadata, or set modification times after validation.
/// Neither option applies permission bits, ownership, links or attributes.
export enum Metadata {
    Ignore
    Times
}

Join(a: &Arena, parent: str, leaf: str): OutOfMemory!str from a {
    if parent.EndsWith("/") { return try a.Fmt("{parent}{leaf}", (parent, leaf)) }
    return try a.Fmt("{parent}/{leaf}", (parent, leaf))
}

/// Write the contents of root in filesystem traversal order. The root
/// must be a directory. Keep the source stable and the destination outside
/// the tree for the duration of the call. Reject links and special files.
/// Retains names and records in a, with one open directory per level and
/// one body at a time. Flushes w on success. Discard partial output on error.
export CreateTree(
    a: &Arena, io: Io, w: mut Writer, format: Format, root: str, limits: Limits,
): TreeError!void {
    var enc := try Encoder.New(a, io, w, format, limits)
    onerr enc.Abandon()
    if (try fs.StatLink(
        io,
        root,
    )).kind != fs.Kind.Dir { fail Invalid(problem: Problem.Unsupported) }
    try Visit(a, io, mut enc, root, "")
    try enc.Finish()
}

Visit(a: &Arena, io: Io, enc: mut Encoder, dir: str, prefix: str): TreeError!void {
    var d := try fs.Dir.Open(io, dir)
    defer d.Close()
    var temp := try a.Sub()
    defer temp.Free()
    for {
        temp.Reset()
        try Checkpoint(io)
        item := (try d.Next(&temp, io)) else break
        leaf := item.name.Str() else fail Invalid(problem: Problem.Path)
        name := if prefix.Len() == 0 { leaf } else { try Join(&temp, prefix, leaf) }
        try CheckPath(name, enc.index.budget.limits)
        full := try Join(&temp, dir, leaf)
        info := try fs.StatLink(io, full)
        var entry := Entry.Directory(name)
        entry.modified = some(info.modified.Unix())
        entry.permissions = some(Trunc[u16](info.permissions.mode & 0o777))
        match info.kind {
            .Dir {
                var empty := Reader.Of(b"")
                try enc.Add(entry, mut empty)
                try Visit(&temp, io, enc, full, name)
            }
            .File {
                if info.size < 0 { fail Invalid(problem: Problem.Size) }
                entry.kind = Kind.File
                entry.size = some(Cast[int](info.size))
                try AddFile(enc, io, full, entry)
            }
            _ { fail Invalid(problem: Problem.Unsupported) }
        }
    }
}

AddFile(enc: mut Encoder, io: Io, full: str, entry: Entry): TreeError!void {
    var f := try fs.Open(io, full)
    onerr f.Abandon()
    var buf: [4096]u8 = Zero()
    var r := f.Reader(io, mut buf)
    try enc.Add(entry, mut r)
    try f.Close(io)
}

// Only reached after this call has created root exclusively.
DiscardTree(io: Io, root: str) {
    fs.RemoveAll(io.NoCancel(), root) else {}
}

/// Expand a complete stream under a new directory. Its parent must exist,
/// be trusted and remain stable. Give this operation exclusive access to
/// the destination until it returns. Existing roots are never modified.
/// Each directory and file is created exclusively. On a later error close
/// handles and attempt to remove the new tree without cancellation. A
/// filesystem error during cleanup can leave partial files. No atomic
/// publication is implied. Metadata.Times sets whole-second modification
/// times only after all records have been checked.
export Extract(
    a: &Arena, io: Io, src: mut Reader, format: Format, root: str, limits: Limits, metadata: Metadata,
): TreeError!void {
    var d := try Decoder.New(a, io, src, format, limits)
    try fs.MakeDir(io, root)
    onerr DiscardTree(io, root)
    var temp := try a.Sub()
    defer temp.Free()
    for (try d.Next()).IsSome() {
        temp.Reset()
        entry := d.index.At(d.index.entries.Len() - 1)
        full := try Prepare(&temp, io, root, entry, d.index.fresh)
        if entry.kind == Kind.Directory {
            _ = try d.Skip()
        } else {
            try WriteFile(io, mut d, full)
        }
    }
    if metadata == Metadata.Times {
        for i in 0..d.index.entries.Len() {
            try Checkpoint(io)
            temp.Reset()
            entry := d.index.At(i)
            if stamp := entry.modified {
                path := try Join(&temp, root, entry.name)
                try fs.SetModified(io, path, time.FromUnix(stamp, 0))
            }
        }
    }
}

// The index counts newly claimed components. Create only that suffix.
// An unexpected alias on this filesystem therefore fails with Exists,
// including for implicit parent directories.
Prepare(a: &Arena, io: Io, root: str, entry: Entry, fresh: int): TreeError!str from a {
    name := entry.name
    full := try Join(a, root, name)
    var left := 1
    for c in name.AsBytes() {
        if c == b'/' { left += 1 }
    }
    offset := full.Len() - name.Len()
    for i, c in name.AsBytes() {
        if c == b'/' {
            if left <= fresh { try fs.MakeDir(io, full[..offset + i]) }
            left -= 1
        }
    }
    if entry.kind == Kind.Directory && fresh > 0 { try fs.MakeDir(io, full) }
    return full
}

WriteFile(io: Io, d: mut Decoder, path: str): TreeError!void {
    var f := try fs.OpenWith(io, path, fs.CreateNew)
    onerr f.Abandon()
    var buf: [4096]u8 = Zero()
    var w := f.Writer(io, mut buf)
    _ = try d.Copy(mut w)
    try w.Flush()
    try f.Close(io)
}
