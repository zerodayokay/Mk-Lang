// Why: application archives and interchange files have different formats.
// What: pack archive create, list and extract for plain tar and ZIP.
// How: use the Kit for both formats. Check the entire archive before
// printing a listing. A failed create removes only the file it created.

import archives
import std.ascii
import std.cli
import std.fs

/// pack archive [options] ACTION FORMAT INPUT [DESTINATION]
struct ArchiveOptions {
    /// Maximum total decoded bytes (default 512 MiB)
    export max: ?int
    /// Maximum number of files and directories (default 8192)
    export entries: ?int
    /// Restore whole-second modification times when extracting
    export times: bool
    /// Limit the allocator to this many bytes
    export mem_limit: ?int
    /// Report peak and final allocator use
    export stats: bool
    /// create tar|zip DIR FILE, list tar|zip FILE, extract tar|zip FILE NEWDIR
    export args: []str
}

gen cli.Args(ArchiveOptions)

StandardArchive(c: &Ctx, o: &ArchiveOptions): Error!void {
    args := o.args
    if args.Len() < 3 { fail c.Usage("archive", "give an action, tar or zip, and a source") }
    action := args[0]
    format := match args[1] {
        "tar" { archives.Format.Tar }
        "zip" { archives.Format.Zip }
        _ { fail c.Usage("archive", "choose tar or zip") }
    }
    match action {
        "list" {
            if args.Len() != 3 { fail c.Usage("archive", "list takes one file") }
        }
        "create" | "extract" {
            if args.Len() != 4 { fail c.Usage("archive", "give a source and a new destination") }
        }
        _ { fail c.Usage("archive", "choose create, list or extract") }
    }
    if o.times && action != "extract" { fail c.Usage("archive", "--times requires extract") }
    var limits := archives.Limits.Default()
    if max := o.max {
        if max < 0 { fail c.Usage("archive", "--max must be at least zero") }
        limits.total = max
    }
    if count := o.entries {
        if count < 0 || count > 65534 { fail c.Usage("archive", "--entries takes 0 to 65534") }
        limits.entries = count
    }
    var a := Arena.NewIn(c.alloc) else fail c.Fail("archive", OutOfMemory)
    defer a.Free()
    if action == "create" {
        try CreateStandard(c, &a, format, limits, args[2], args[3])
        return
    }
    src := args[2]
    var file := fs.Open(c.io, src) else e fail c.Fail(src, e)
    onerr file.Abandon()
    var buf: [8192]u8 = Zero()
    var r := file.Reader(c.io, mut buf)
    if action == "list" {
        ListStandard(c, &a, mut r, format, limits) else e fail c.Fail(src, e)
    } else {
        dest := args[3]
        mode := if o.times { archives.Metadata.Times } else { archives.Metadata.Ignore }
        archives.Extract(
            &a,
            c.io,
            mut r,
            format,
            dest,
            limits,
            mode,
        ) else e fail c.Fail(dest, e)
    }
    file.Close(c.io) else e fail c.Fail(src, e)
}

InsideSource(root: str, output: str): bool {
    n := root.Len()
    if output.Len() < n { return false }
    if Target.os == Os.Windows {
        if !ascii.EqualFold(root.AsBytes(), output.AsBytes()[..n]) { return false }
        if root.EndsWith("\\") || (output.Len() > n && output.Byte(n) == b'\\') { return true }
    } else if !output.StartsWith(root) { return false }
    return output.Len() == n || root.EndsWith("/") || output.Byte(n) == b'/'
}

RemovePartial(io: Io, path: str) {
    fs.Remove(io.NoCancel(), path) else {}
}

CreateStandard(
    c: &Ctx,
    a: &Arena,
    format: archives.Format,
    limits: archives.Limits,
    root: str,
    dest: str,
): Error!void {
    base := fs.RealPath(a, c.io, root) else e fail c.Fail(root, e)
    var file := fs.OpenWith(c.io, dest, fs.CreateNew) else e fail c.Fail(dest, e)
    onerr RemovePartial(c.io, dest)
    onerr file.Abandon()
    path := fs.RealPath(a, c.io, dest) else e fail c.Fail(dest, e)
    if InsideSource(
        base,
        path,
    ) { fail c.Usage("archive", "create the output outside the source directory") }
    var buf: [8192]u8 = Zero()
    var w := file.Writer(c.io, mut buf)
    archives.CreateTree(a, c.io, mut w, format, root, limits) else e fail c.Fail(root, e)
    file.Close(c.io) else e fail c.Fail(dest, e)
}

ListStandard(
    c: &Ctx, a: &Arena, r: mut Reader, format: archives.Format, limits: archives.Limits,
): archives.Error!void {
    var d := try archives.Decoder.New(a, c.io, r, format, limits)
    for (try d.Next()).IsSome() { _ = try d.Skip() }
    var i := 0
    for entry := try d.At(i) {
        kind := if entry.kind == archives.Kind.Directory { "dir" } else { "file" }
        try c.sys.Print("{kind} {size} {name}\n", (kind, size: entry.size.Must(), name: entry.name))
        i += 1
    }
}
