// Why: a caller has to budget input, paths, output and bookkeeping before
// deciding where a stream can be unpacked.
// What: the common metadata, limits and failure contract of tar and ZIP.
// How: validate before allocating. Charge decoded bytes before each write.

import std.time

/// The stream format. Callers choose it explicitly before reading a header.
export enum Format {
    Tar
    Zip
}

/// Regular files and directories are the only accepted filesystem objects.
export enum Kind {
    File
    Directory
}

/// A path relative to the archive root without a trailing slash. Sizes
/// count uncompressed bytes. A ZIP descriptor may defer the size until
/// Copy or Skip. Modified is whole Unix seconds, using UTC for ZIP's local
/// fields. Permissions contains only the low nine Unix mode bits, available
/// for ZIP after the central directory has been validated.
export plain view struct Entry {
    export name: str
    export kind: Kind
    export size: ?int
    export modified: ?i64
    export permissions: ?u16
}

/// A file without optional metadata. Tar needs a size. ZIP can determine
/// the size while compressing a source of unknown length.
export Entry.File(name: str, size: ?int): Entry from name {
    return Entry(name, kind: Kind.File, size, ..zero)
}

/// An empty directory without optional metadata.
export Entry.Directory(name: str): Entry from name {
    return Entry(name, kind: Kind.Directory, size: some(0), ..zero)
}

/// Upper bounds for the entire operation. entries counts explicit records.
/// name and names count UTF-8 bytes in one path and all paths. depth counts
/// components. file and total count decoded bytes per file and overall.
/// wire includes headers, data, padding and the trailer.
export struct Limits {
    export entries: int
    export name: int
    export names: int
    export depth: int
    export file: int
    export total: int
    export wire: int
}

/// Up to 8,192 paths of at most 32 components, 1 KiB per path and 8 MiB
/// overall. Up to 256 MiB per file, 512 MiB decoded and 1 GiB on the wire.
export Limits.Default(): Limits {
    return Limits(entries: 8192, name: 1024, names: 8 << 20, depth: 32,
        file: 256 << 20, total: 512 << 20, wire: 1 << 30)
}

/// The reason a stream operation failed. State means a missing or pending
/// body, a failed stream or an attempt to inspect incomplete metadata.
export enum Problem {
    State
    Limits
    Path
    Conflict
    Unsupported
    Truncated
    Header
    Size
    Checksum
    Directory
}

/// A rejected header, payload or API transition.
export error Invalid(problem: Problem)

/// Stream errors. Source and sink errors keep their standard identities.
/// A cancelled checkpoint returns Canceled. An underlying reader or writer
/// can also report an interrupted operation as ReadError or WriteError.
export type Error = Invalid | ReadError | WriteError | OutOfMemory | Canceled

// Reserve 0xffff and 0xffffffff for ZIP64. Bound component walks even if
// a caller mistakenly grants unlimited path storage.
const MaxZip = 0xffff_fffe
const Block = 16384

Limits.Check(self, format: Format): Invalid!void {
    if self.entries < 0 || self.entries > 65534 || self.name < 0 || self.name > 4096 ||
        self.depth < 0 || self.depth > 128 || self.names < 0 ||
        self.file < 0 || self.total < 0 || self.wire < 0 {
        fail Invalid(problem: Problem.Limits)
    }
    if format == Format.Zip && (self.wire > MaxZip || self.file > MaxZip) {
        fail Invalid(problem: Problem.Limits)
    }
}

Checkpoint(io: Io): Canceled!void {
    try io.Sleep(time.Millis(0))
}

struct Budget {
    limits: Limits
    names: int
    total: int
}

Budget.Accept(mut self, name: str, count: int, size: ?int): Invalid!void {
    if count >= self.limits.entries || name.Len() > self.limits.names - self.names {
        fail Invalid(problem: Problem.Limits)
    }
    if n := size {
        if n < 0 { fail Invalid(problem: Problem.Size) }
        if n > self.limits.file || n > self.limits.total - self.total {
            fail Invalid(problem: Problem.Limits)
        }
    }
    try CheckPath(name, self.limits)
    self.names += name.Len()
}

// At most one byte beyond the accepted length is needed to distinguish
// exact exhaustion from an extra byte.
Budget.Want(&self, count: int, declared: ?int, capacity: int): int {
    var left := self.limits.file - count
    total := self.limits.total - self.total
    if total < left { left = total }
    if n := declared {
        if n - count < left { left = n - count }
    }
    return if left < capacity { left + 1 } else { capacity }
}

Budget.Charge(mut self, have: int, n: int): Invalid!void {
    if n > self.limits.file - have || n > self.limits.total - self.total {
        fail Invalid(problem: Problem.Limits)
    }
    self.total += n
}
