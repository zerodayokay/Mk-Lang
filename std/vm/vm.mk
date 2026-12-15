// Why: a JIT, a sandbox's cage or an arena of its own needs address space
// the program manages itself: reserved, committed and protected by page.
//
// What: Reserve, and Region with Base, Size, Commit, Decommit, Protect and
// Release; Prot; CodeRegion (New, Reserve, ReserveAligned, Size, Entry,
// Commit, Decommit, Edit, EditRange, RegisterUnwind, UnregisterUnwind,
// Release) and CodeWriter (Bytes, Flush, Done); PageSize; and the Error set.
// CodeRegion.Split and CodeSlice are codeslice.mk's.
//
// How: every function and method is callable only in `unsafe` (E1101),
// as fs.Map is: a Region hands out raw
// addresses whose pages may be inaccessible, and a CodeRegion runs what it
// is given. W^X on every page: Prot has no executable value, and a
// CodeRegion's executable mapping is never writable. On Windows and Linux
// its writable and executable views are two mappings of one memory (the
// writable view read-write and never executable, the executable view
// read-execute and never writable throughout, so Edit, EditRange and Done
// perform zero VirtualProtect/mprotect system calls); on arm64 macOS it is
// one MAP_JIT mapping whose write-vs-execute mode switches per thread via
// pthread_jit_write_protect_np when the host supports it, else a private
// anonymous mapping toggled between read-write and read-execute via mprotect
// (as on x86_64 macOS). A code region keeps a commit bitmap as a Region
// does, and a claim bitmap of the pages live CodeSlices hold. Built on
// std.sys's pages (Reserve, Commit, Decommit, Release, PageSize, VmProtect,
// VmCodeNew, VmCodeCommit, VmCodeDecommit, VmCodePerPage, VmCodeBeginWrite,
// VmCodeEndWrite, VmCodeProtect, VmCodeFree, VmFlush, VmCodeRegisterUnwind,
// VmCodeUnregisterUnwind). There is no large-page support.

import std.atomic
import std.raw
import std.rt
import std.sys

/// An offset, length or size is not a whole number of pages, or is
/// outside the region.
export error Misaligned
/// This target cannot do it.
export error Unsupported
/// The OS refused, with its code (GetLastError on Windows, errno on Linux
/// and macOS).
export error Os(code: i64)

/// Every way a std.vm operation fails.
export open type Error = OutOfMemory | Misaligned | Unsupported | Os

/// The OS's page size in bytes. Every offset and length a Region takes is
/// a multiple of it. O(1); allocates nothing.
export PageSize(): int {
    return sys.PageSize()
}

/// Reserved address space: size bytes from Base, with no access until
/// Commit. It is linear: end it with Release, which gives back the whole
/// range. Send and Share, derived from its fields: the reservation is the
/// process's, its commit bitmap is read and written atomically, and two
/// tasks that commit, decommit or protect overlapping ranges at once exclude
/// each other themselves.
export linear struct Region {
    at: uint
    n: int
    // bits: one bit per page, set while the page is committed, so Protect
    // refuses an uncommitted page on every target and Commit skips committed
    // ones. For regions up to one bitmap page (128 MiB at 4 KiB pages), bits
    // is committed whole at Reserve and bdir is 0. For larger regions (up to
    // multi-TiB cages), bits is reserved uncommitted and bdir holds a small
    // committed directory (64-byte lock header + 1 bit per page of bits; 4 KiB
    // total for a 1 TiB region) that demand-commits bitmap pages on first Commit.
    bits: uint
    bitn: int
    bdir: uint
    dirn: int
}

// Pages is whether n is a non-negative multiple of the page size.
Pages(n: int): bool {
    return n >= 0 && n % sys.PageSize() == 0
}

/// Reserves size bytes of address space, a whole number of pages, at an
/// address that is a multiple of align. align is a power of two; an align
/// below a page acts as a page. No page is committed: on Linux the
/// reservation is MAP_NORESERVE, so a large reservation (1 TiB) costs no
/// commit charge.
///
/// The Region tracks committed pages in a bitmap (one bit per page, rounded up
/// to whole pages). Regions over one bitmap page (> 128 MiB at 4 KiB pages)
/// use a two-level sparse bitmap whose pages are committed on demand, costing
/// a single committed directory page even for 1 TiB reservations.
///
/// Fails with Misaligned for a size or align of the wrong form, and
/// OutOfMemory when the OS has no such range. O(1) system calls; allocates
/// nothing on the heap.
export Reserve(size: int, align: int): Error!Region {
    if size <= 0 || !Pages(size) || align <= 0 || (align & (align - 1)) != 0 {
        fail Misaligned
    }
    ps := sys.PageSize()
    var al := align
    if al < ps {
        al = ps
    }
    p := sys.Reserve(size, al)
    if raw.IsNull(p) {
        fail OutOfMemory
    }
    bitn := BitBytes(size)
    if bitn <= ps {
        b := NewBits(bitn)
        if raw.IsNull(b) {
            sys.Release(p, size)
            fail OutOfMemory
        }
        return Region(at: raw.Addr(p), n: size, bits: raw.Addr(b), bitn: bitn, bdir: 0, dirn: 0)
    }
    b := sys.Reserve(bitn, ps)
    if raw.IsNull(b) {
        sys.Release(p, size)
        fail OutOfMemory
    }
    dirn := DirBytes(bitn)
    d := NewBits(dirn)
    if raw.IsNull(d) {
        sys.Release(b, bitn)
        sys.Release(p, size)
        fail OutOfMemory
    }
    return Region(at: raw.Addr(p), n: size, bits: raw.Addr(b), bitn: bitn, bdir: raw.Addr(d), dirn: dirn)
}

// DirBytes is the committed byte size of the two-level sparse bitmap directory
// for a commit bitmap of bitn bytes: a 64-byte lock header plus one bit per
// page of bits, rounded up to whole pages.
DirBytes(bitn: int): int {
    ps := sys.PageSize()
    bpages := bitn / ps
    words := (bpages + 63) / 64
    return (64 + words * 8 + ps - 1) / ps * ps
}

// DirLock is the spinlock word at offset 0 of bdir.
DirLock(bdir: uint): &raw.Atomic[u32] {
    unsafe "bdir is a committed sparse directory page live until Region.Release" {
        return &*raw.FromAddr[raw.Atomic[u32]](bdir)
    }
}

// DirWord is directory bitmap word w (starting at offset 64 of bdir).
DirWord(bdir: uint, w: int): &raw.Atomic[u64] {
    unsafe "w lies inside bdir's committed directory words" {
        return &*raw.FromAddr[raw.Atomic[u64]](bdir + 64 + Trunc[uint](w * 8))
    }
}

// DirBitPresent reports whether bitmap page bp of bits is already committed.
DirBitPresent(bdir: uint, bp: int): bool {
    if bdir == 0 {
        return true
    }
    w := bp / 64
    bit: u64 = 1 << Trunc[u64](bp & 63)
    return (DirWord(bdir, w).Load() & bit) != 0
}

// EnsureBitPages commits every bitmap page of bits covering region pages
// [first, end) when bdir != 0, returning false on OutOfMemory.
EnsureBitPages(bits: uint, bdir: uint, first: int, end: int): bool {
    if bdir == 0 || first >= end {
        return true
    }
    ps := sys.PageSize()
    first_bp := (first / 64 * 8) / ps
    last_bp := ((end - 1) / 64 * 8) / ps
    var bp := first_bp
    for bp <= last_bp {
        if !DirBitPresent(bdir, bp) {
            lock := DirLock(bdir)
            for lock.Swap(1) != 0 {
                atomic.Pause()
            }
            if !DirBitPresent(bdir, bp) {
                var ok := false
                unsafe "bitmap page bp lies inside the bits reservation made by Reserve" {
                    ok = sys.CommitStack(raw.FromAddr[u8](bits + Trunc[uint](bp * ps)), ps)
                }
                if !ok {
                    lock.Store(0)
                    return false
                }
                w := bp / 64
                bit: u64 = 1 << Trunc[u64](bp & 63)
                _ = DirWord(bdir, w).OrOrd(bit, 4)
            }
            lock.Store(0)
        }
        bp += 1
    }
    return true
}

// SparseNextPage is NextPage over a possibly sparse commit bitmap: uncommitted
// bitmap pages are skipped without touching their memory.
SparseNextPage(bits: uint, bdir: uint, from: int, end: int, on: bool): int {
    if bdir == 0 {
        return NextPage(bits, from, end, on)
    }
    ps := sys.PageSize()
    pages_per_bpage := (ps / 8) * 64
    var p := from
    for p < end {
        bp := p / pages_per_bpage
        if !DirBitPresent(bdir, bp) {
            if !on {
                return p
            }
            p = (bp + 1) * pages_per_bpage
            continue
        }
        w := p / 64
        var word := BitWord(bits, w).LoadOrd(0)
        if !on {
            word = ~word
        }
        word = word & RangeMask(w, p, end)
        if word != 0 {
            var i := 0
            for word & 1 == 0 {
                word = word >> 1
                i += 1
            }
            return w * 64 + i
        }
        p = (w + 1) * 64
    }
    return end
}

// SparseAllCommitted reports whether every page in [first, first + k) is committed.
SparseAllCommitted(bits: uint, bdir: uint, first: int, k: int): bool {
    return SparseNextPage(bits, bdir, first, first + k, false) == first + k
}

// SparseClearPages clears commit bits of [first, first + k), skipping
// uncommitted bitmap pages cleanly.
SparseClearPages(bits: uint, bdir: uint, first: int, k: int) {
    if bdir == 0 {
        MarkPages(bits, first, k, false)
        return
    }
    ps := sys.PageSize()
    words_per_bpage := ps / 8
    end := first + k
    var w := first / 64
    for w * 64 < end {
        bp := w / words_per_bpage
        if !DirBitPresent(bdir, bp) {
            w = (bp + 1) * words_per_bpage
            continue
        }
        m := RangeMask(w, first, end)
        _ = BitWord(bits, w).AndOrd(~m, 0)
        w += 1
    }
}

// BitBytes is the size of the commit bitmap of a region of size bytes: one
// bit per page, rounded up to whole pages.
BitBytes(size: int): int {
    ps := sys.PageSize()
    words := (size / ps + 63) / 64
    return (words * 8 + ps - 1) / ps * ps
}

// NewBits reserves and commits a commit bitmap of bitn bytes (BitBytes),
// every bit clear; null when the OS refuses, with nothing left behind.
NewBits(bitn: int): *u8 {
    b := sys.Reserve(bitn, sys.PageSize())
    if raw.IsNull(b) {
        return b
    }
    if !sys.CommitStack(b, bitn) {
        sys.Release(b, bitn)
        return raw.Null[u8]()
    }
    return b
}

// BitWord is word w of the commit bitmap at bits (pages 64 * w to
// 64 * w + 63), a Region's or a CodeRegion's, as an atomic.
BitWord(bits: uint, w: int): &raw.Atomic[u64] {
    unsafe "word w lies in the bitmap at bits, committed whole when its region was made and live until the region is released; every access to it is atomic" {
        return &*raw.FromAddr[raw.Atomic[u64]](bits + Trunc[uint](w * 8))
    }
}

// RangeMask is the bits of word w that pages [first, end) cover (end >
// first, and the range meets the word).
RangeMask(w: int, first: int, end: int): u64 {
    var lo := first - w * 64
    if lo < 0 {
        lo = 0
    }
    var hi := end - w * 64
    if hi > 64 {
        hi = 64
    }
    top: u64 = if hi == 64 { 0xFFFF_FFFF_FFFF_FFFF } else { (1 << Trunc[u64](hi)) - 1 }
    return top & ~((1 << Trunc[u64](lo)) - 1)
}

// MarkPages sets (on) or clears the commit bits of pages [first, first + k),
// a word at a time: one atomic read-modify-write per 64 pages, so a large
// range costs few atomic operations.
MarkPages(bits: uint, first: int, k: int, on: bool) {
    end := first + k
    var w := first / 64
    for w * 64 < end {
        m := RangeMask(w, first, end)
        // Edge: relaxed; the bitmap is only a record of which pages this
        // Region's own calls committed, read by its later calls; a caller
        // that runs them on several threads at once orders them itself.
        if on {
            _ = BitWord(bits, w).OrOrd(m, 0)
        } else {
            _ = BitWord(bits, w).AndOrd(~m, 0)
        }
        w += 1
    }
}

// AllCommitted is whether every page of [first, first + k) is committed, a
// word at a time.
AllCommitted(bits: uint, first: int, k: int): bool {
    return NextPage(bits, first, first + k, false) == first + k
}

// NextPage is the first page of [from, end) whose commit bit is set (on)
// or clear (not on), or end when there is none: one load per 64 pages.
NextPage(bits: uint, from: int, end: int, on: bool): int {
    var p := from
    for p < end {
        w := p / 64
        // Edge: relaxed, as MarkPages.
        var word := BitWord(bits, w).LoadOrd(0)
        if !on {
            word = ~word
        }
        word = word & RangeMask(w, p, end)
        if word != 0 {
            var i := 0
            for word & 1 == 0 {
                word = word >> 1
                i += 1
            }
            return w * 64 + i
        }
        p = (w + 1) * 64
    }
    return end
}

// BadRange panics with the bounds code (2): a range that is not whole pages
// inside the region is a programming error, as a slice bound is.
BadRange(op: str): never {
    raw.Fail(2, op)
}

// Span is [offset, offset + len) of r checked against its pages: the base
// pointer, or null when it is not page-aligned or not inside r.
Span(r: &Region, offset: int, len: int): *u8 {
    if !Pages(offset) || !Pages(len) || len == 0 || offset > r.n - len {
        return raw.Null[u8]()
    }
    unsafe "an address inside the region r reserved, checked above; only made, not read" {
        return raw.FromAddr[u8](r.at + Trunc[uint](offset))
    }
}

/// The first address of the region, which a program reads and writes
/// through once it has committed pages. O(1); allocates nothing.
export Region.Base(&self): uint {
    return self.at
}

/// The region's size in bytes, a whole number of pages. O(1); allocates
/// nothing.
export Region.Size(&self): int {
    return self.n
}

/// Commits [offset, offset + len). Its uncommitted pages become read-write
/// and read as zero, charged against the OS's commit limit. Pages already
/// committed keep their contents and protection, on every target.
/// Concurrent calls on overlapping ranges are the caller's to exclude.
///
/// Fails with OutOfMemory when the OS refuses the charge, and the runs of
/// pages committed before it stay committed; with Misaligned for a range
/// that is not whole pages inside the region. O(len / (64 pages)) bitmap
/// words, plus one system call per run of uncommitted pages; allocates
/// nothing.
export Region.Commit(&self, offset: int, len: int): Error!void {
    p := Span(self, offset, len)
    if raw.IsNull(p) {
        fail Misaligned
    }
    ps := sys.PageSize()
    first := offset / ps
    end := (offset + len) / ps
    if !EnsureBitPages(self.bits, self.bdir, first, end) {
        fail OutOfMemory
    }
    var at := SparseNextPage(self.bits, self.bdir, first, end, false)
    for at < end {
        stop := SparseNextPage(self.bits, self.bdir, at, end, true)
        unsafe "pages [at, stop) lie inside the region, checked by Span above" {
            if !sys.Commit(raw.FromAddr[u8](self.at + Trunc[uint](at * ps)), (stop - at) * ps) {
                fail OutOfMemory
            }
        }
        MarkPages(self.bits, at, stop - at, true)
        at = SparseNextPage(self.bits, self.bdir, stop, end, false)
    }
}

/// Drops the contents and the commit charge of [offset, offset + len). The
/// address space stays reserved, with no access. A range that is not whole
/// pages inside the region panics with the bounds code (2). One system
/// call, plus one bitmap read-modify-write per 64 pages; allocates
/// nothing. O(len / (64 pages)).
export Region.Decommit(&self, offset: int, len: int) {
    p := Span(self, offset, len)
    if raw.IsNull(p) {
        BadRange("Region.Decommit: not whole pages inside the region")
    }
    sys.Decommit(p, len)
    ps := sys.PageSize()
    SparseClearPages(self.bits, self.bdir, offset / ps, len / ps)
}

/// Sets the protection of the committed pages [offset, offset + len) to
/// None (any access faults), Read or ReadWrite; never executable.
///
/// Fails with Os(487) when a page in the range is not committed, on every
/// target: 487 is Windows' ERROR_INVALID_ADDRESS, and std gives the same
/// code on Linux. Fails with Misaligned for a range that is not whole
/// pages inside the region. One bitmap load per 64 pages and one system
/// call; allocates nothing. O(len / (64 pages)).
export Region.Protect(&self, offset: int, len: int, p: Prot): Error!void {
    at := Span(self, offset, len)
    if raw.IsNull(at) {
        fail Misaligned
    }
    ps := sys.PageSize()
    if !SparseAllCommitted(self.bits, self.bdir, offset / ps, len / ps) {
        fail Os(code: 487)
    }
    code: u32 = match p {
        .None { 0 }
        .Read { 1 }
        .ReadWrite { 2 }
    }
    e := sys.VmProtect(at, len, code)
    if e != 0 {
        fail Os(code: e)
    }
}

/// Returns a bounded atomic `SharedBytes` view over `[offset, offset + len)`
/// borrowing `self`. Panics with bounds code 2 when `[offset, offset + len)`
/// falls outside `self`. Safe: accessing uncommitted or `Prot.None` pages
/// traps deterministically and the borrow prevents use after `Release`.
export Region.AsSharedBytes(&self, offset: int, len: int): atomic.SharedBytes from self {
    if offset < 0 || len < 0 || offset > self.n || len > self.n - offset {
        BadRange("Region.AsSharedBytes: range out of bounds")
    }
    unsafe "offset..offset+len lies inside self's live reservation kept alive by from self; SharedBytes performs only atomic byte/word accesses" {
        bytes := raw.Slice[atomic.Atomic[u8]](raw.FromAddr[atomic.Atomic[u8]](self.at + Trunc[uint](offset)), len)
        return atomic.SharedBytes.FromAtomic(bytes)
    }
}

/// Queries the OS reservation/commit state and protection of the page at
/// `offset` inside `self`. Returns `ok: false` when `offset` is out of range
/// or the target does not support page queries.
export Region.QueryPage(&self, offset: int): PageInfo {
    if offset < 0 || offset >= self.n {
        return PageInfo(ok: false, reserved: false, committed: false, prot: Prot.None, other_prot: false, executable: false)
    }
    return QueryPage(self.at + Trunc[uint](offset))
}

/// Gives back the whole reservation, committed pages included, and its commit
/// bitmap reservations. O(1) system calls; allocates nothing.
export Region.Release(self) {
    Region(at, n, bits, bitn, bdir, dirn) := self
    unsafe "at, bits, and optional bdir are the reservations Reserve made, released once: Release takes the linear region" {
        sys.Release(raw.FromAddr[u8](at), n)
        sys.Release(raw.FromAddr[u8](bits), bitn)
        if bdir != 0 {
            sys.Release(raw.FromAddr[u8](bdir), dirn)
        }
    }
}

/// Snapshot of a single virtual-memory page's OS state and protection.
export struct PageInfo {
    /// True when the OS query succeeded.
    export ok: bool
    /// True when the page is reserved without commit backing (`MEM_RESERVE` / `PROT_NONE`).
    export reserved: bool
    /// True when the page is committed (`MEM_COMMIT` / accessible mapping).
    export committed: bool
    /// Normalized protection (`Prot.None`, `Prot.Read`, or `Prot.ReadWrite`).
    export prot: Prot
    /// True when the OS reported a protection outside `None`/`Read`/`ReadWrite` (such as executable or guard bits).
    export other_prot: bool
    /// True when the page is committed and executable.
    export executable: bool
}

/// Reports whether `QueryPage` is supported on this target (true on Windows
/// and Linux, false on macOS and Nutshell).
export QuerySupported(): bool {
    return sys.VmQuerySupported()
}

/// Queries the OS reservation/commit state and protection of the virtual page
/// holding `addr` without dereferencing `addr`.
export QueryPage(addr: uint): PageInfo {
    q := sys.VmQuery(addr)
    p := if q.prot == 2 { Prot.ReadWrite } else if q.prot == 1 { Prot.Read } else { Prot.None }
    return PageInfo(
        ok: q.ok,
        reserved: q.reserved,
        committed: q.committed,
        prot: p,
        other_prot: q.other_prot,
        executable: q.executable,
    )
}

/// A page protection for Region.Protect. There is no executable value: no
/// page is both writable and executable (W^X), and code runs only from a
/// CodeRegion's executable view.
export enum Prot {
    /// No access.
    None
    /// Read only.
    Read
    /// Read and write.
    ReadWrite
}

/// Memory for generated machine code, enforcing W^X on every target: no page
/// is writable and executable at once. To emit or patch code, call Edit or
/// EditRange to open a linear CodeWriter, write through CodeWriter.Bytes,
/// flush the instruction cache with CodeWriter.Flush, close the window with
/// CodeWriter.Done, register optional unwind data with RegisterUnwind, and run
/// at Entry. To let several tasks emit code at once while others run it,
/// Split hands out CodeSlices, linear handles on disjoint page ranges.
///
/// On Windows it is a pagefile-backed section mapped twice (a read-write
/// view that is never executable, and a read-execute view that is never
/// writable, untouched throughout, so Edit, EditRange and Done require zero
/// VirtualProtect system calls); on Linux a memfd mapped twice the same way
/// (zero mprotect system calls on Edit/EditRange/Done); on arm64 macOS a
/// MAP_JIT mapping whose write-vs-execute mode switches per thread through
/// pthread_jit_write_protect_np when the host supports it, falling back to a
/// private anonymous mapping toggled between read-write during Edit and
/// read-execute outside it via mprotect (as on x86_64 macOS) when it does not.
///
/// A region from New is committed whole; one from Reserve or ReserveAligned
/// has no page committed until Commit takes it, and Decommit gives pages
/// back. Linear: end it with Release.
///
/// Send and Share: a task may own it, edit it and release it, and several
/// tasks may run its code through a & while none edits. A CodeWriter is
/// neither, so it stays on the task that opened it.
export linear struct CodeRegion {
    c: sys.VmCode
    n: int
    // bits: the region's two bitmaps, one bit per page each, BitBytes(n)
    // bytes apiece in one reservation of bitn bytes: first the commit
    // bitmap (as a Region's: set while the page is committed; New sets
    // every bit), then the claim bitmap (set while a live CodeSlice holds
    // the page).
    bits: uint
    bitn: int
}

// A CodeRegion owns its OS mapping, which belongs to the process and not to a
// thread on any target, so whichever task holds it may Commit, Edit and
// Release it: Send. Only its raw view pointers (sys.VmCode's w and x) stop the
// derivation. Its methods on &self are Size and Entry, which read fields that
// never change after New or Reserve, and Split, which changes only the claim
// bitmap, atomically; every other change takes mut self or self: Share. The
// one per-thread state, arm64 macOS's JIT write mode, is the thread's, not
// the region's: a thread is in execute mode outside a window (New puts its
// own back there), and only a CodeWriter switches it. A CodeWriter holds raw
// pointers, so it is neither Send nor Share.
unsafe impl Send for CodeRegion {}
unsafe impl Share for CodeRegion {}

/// An open exclusive write window into a CodeRegion or a CodeSlice, returned
/// by Edit or EditRange. It borrows the region or slice mutably while live,
/// so no concurrent Edit, Commit, Decommit, Entry or Release can touch it
/// until Done closes the window. Write code through Bytes, flush the
/// instruction cache with Flush, and end the window with Done.
///
/// Linear: every path must close it with Done (use `defer w.Done()`). Do not
/// hold a CodeWriter across an Io wait or task suspension: on arm64 macOS
/// JIT write protection belongs to the calling OS thread, so resuming on
/// another carrier would leave the original carrier write-enabled. For the
/// same reason it is neither Send nor Share (its raw pointers to the views
/// assert nothing), so it never passes to another task. The checker lets
/// its Bytes go to a task, but the scope's join, a wait, then comes before
/// Done, and on arm64 macOS with MAP_JIT a write from a thread other than
/// the one that opened the window faults: write them on this task.
export linear view struct CodeWriter {
    c: sys.VmCode
    bits: uint
    off: int
    len: int
    ranged: bool
}

/// A code region of size bytes, rounded up to whole pages, committed whole
/// and executable at Entry.
///
/// Fails with Misaligned for a size that is not positive, Os when the OS
/// refuses (Os(38), ENOSYS, on x86_64-nutshell), and OutOfMemory if its
/// bitmaps (two bits per page rounded up to a page) or the dynamic region
/// table cannot commit an additional backing page. O(Size / (64 pages))
/// bitmap words and O(1) system calls; allocates nothing on the heap.
export CodeRegion.New(size: int): Error!CodeRegion {
    n := try CodeSize(size)
    return try CodeMake(n, sys.PageSize(), true)
}

/// A code region of size bytes, rounded up to whole pages, reserved with
/// no page committed. A page can be written (inside Edit) and run only once
/// Commit takes it. A write to a page not committed faults, and so does a
/// read or call into one (a call into one faults as a fault in a code
/// region, which goes to runtime.AddFaultFilter's filters). On Windows it is
/// a section made SEC_RESERVE; on Linux a memfd with both views mapped with
/// no access; on macOS a mapping with PROT_NONE (MAP_JIT on arm64).
///
/// Fails as New does. O(1) system calls; allocates nothing on the heap.
export CodeRegion.Reserve(size: int): Error!CodeRegion {
    n := try CodeSize(size)
    return try CodeMake(n, sys.PageSize(), false)
}

/// A code region as Reserve makes, whose executable view starts at a
/// multiple of align, so Entry(0) % align == 0: a JIT can find a code
/// address's region by masking, or place code within a branch's reach of an
/// aligned base. align is a power of two; an align below a page acts as a
/// page. An align past the page size (past 64 KiB on Windows) reserves
/// align more bytes of address space, never committed, for the life of the
/// region.
///
/// Fails with Misaligned for a size that is not positive or an align that
/// is not a positive power of two, OutOfMemory when size and align together
/// pass 2^62, and as New does. O(1) system calls; allocates nothing on the
/// heap.
export CodeRegion.ReserveAligned(size: int, align: int): Error!CodeRegion {
    n := try CodeSize(size)
    if align <= 0 || (align & (align - 1)) != 0 {
        fail Misaligned
    }
    var al := align
    if al < sys.PageSize() {
        al = sys.PageSize()
    }
    if al > (1 << 62) - n {
        fail OutOfMemory
    }
    return try CodeMake(n, al, false)
}

// CodeMake makes a code region of n bytes (whole pages) whose executable
// view starts at a multiple of align (a power of two, at least a page),
// committed whole (commit) or not at all, with its bitmaps.
CodeMake(n: int, align: int, commit: bool): Error!CodeRegion {
    bitn := 2 * BitBytes(n)
    b := NewBits(bitn)
    if raw.IsNull(b) {
        fail OutOfMemory
    }
    c := sys.VmCodeNew(n, align, commit)
    if c.err != 0 {
        sys.Release(b, bitn)
        fail Os(code: c.err)
    }
    if !CodeAdd(&c, n) {
        sys.Release(b, bitn)
        fail OutOfMemory
    }
    if commit {
        MarkPages(raw.Addr(b), 0, n / sys.PageSize(), true)
    }
    return CodeRegion(c: c, n: n, bits: raw.Addr(b), bitn: bitn)
}

// CodeSize is size rounded up to whole pages: Misaligned for a size that is
// not positive, OutOfMemory past 2^62.
CodeSize(size: int): Error!int {
    if size <= 0 {
        fail Misaligned
    }
    if size > (1 << 62) {
        fail OutOfMemory
    }
    ps := sys.PageSize()
    return (size + ps - 1) / ps * ps
}

// CodeAdd records c's executable view in the fault path's table of code
// regions, so a fault in it goes to runtime.AddFaultFilter's filters and is
// never reported as a fault in Mk code; when the table is full it
// gives both views back and is false.
CodeAdd(c: &sys.VmCode, n: int): bool {
    if !sys.CodeRegionAdd(raw.Addr(c.x), raw.Addr(c.x) + Trunc[uint](n)) {
        sys.VmCodeFree(c, n)
        return false
    }
    return true
}

// Inside is whether [offset, offset + len) is whole pages inside n bytes,
// len 0 included.
Inside(offset: int, len: int, n: int): bool {
    return Pages(offset) && Pages(len) && offset <= n && len <= n - offset
}

/// The region's size in bytes, a whole number of pages. O(1); allocates
/// nothing.
export CodeRegion.Size(&self): int {
    return self.n
}

/// The executable address of the byte at offset, to pass to
/// raw.FnFromAddr, which makes the fn value. An offset outside
/// [0, Size()) panics with the bounds code (2). O(1); allocates nothing.
export CodeRegion.Entry(&self, offset: int): uint {
    if offset < 0 || offset >= self.n {
        BadRange("CodeRegion.Entry: offset outside the region")
    }
    return raw.Addr(self.c.x) + Trunc[uint](offset)
}

/// Commits [offset, offset + len). Its pages not yet committed read as zero
/// and become sealed (non-writable until Edit) and executable at Entry.
/// Pages already committed keep their contents and protection. On a region
/// from New, whose pages are all committed until Decommit, it only checks
/// the range. Taking mut self prevents Commit from racing with Edit, Entry
/// or a live CodeSlice.
///
/// Fails with Misaligned for a range that is not whole pages inside the
/// region, and Os when the OS refuses; the runs committed before it stay
/// committed. O(len / (64 pages)) bitmap words, plus one system call per
/// run of uncommitted pages (two on Linux; on Windows two per run of pages
/// in one OS state, plus one, and the pages Decommit took are zeroed:
/// O(len) for those); allocates nothing.
export CodeRegion.Commit(mut self, offset: int, len: int): Error!void {
    if len == 0 || !Inside(offset, len, self.n) {
        fail Misaligned
    }
    try CodeCommitRuns(&self.c, self.bits, offset, len)
}

/// Decommits [offset, offset + len): its committed pages lose their
/// contents and all access, so a read, write or call into one faults (as a
/// fault in a code region) until Commit takes it again, when it reads as
/// zero. Pages not committed are left alone. On Linux and macOS the pages'
/// memory is given back; on Windows a section's page cannot be decommitted
/// on its own, so Decommit takes away access and marks the page's contents
/// unwanted (MEM_RESET: the OS may drop it from memory without writing it
/// to the paging file), and the page keeps its commit charge until Release;
/// Commit zeroes it when it takes it back. Decommit touches no page. Code a
/// task still runs there faults: the fn values made from Entry into the
/// range are dead.
///
/// Fails with Misaligned for a range that is not whole pages inside the
/// region, and Os when the OS refuses; the runs decommitted before it stay
/// decommitted. O(len / (64 pages)) bitmap words, plus three system calls
/// per run of committed pages; allocates nothing.
export CodeRegion.Decommit(mut self, offset: int, len: int): Error!void {
    if len == 0 || !Inside(offset, len, self.n) {
        fail Misaligned
    }
    try CodeDecommitRuns(&self.c, self.bits, offset, len)
}

// CodeCommitRuns commits each run of uncommitted pages in [offset, offset +
// len), whole pages inside the region whose views are c and whose commit
// bitmap is at bits.
CodeCommitRuns(c: &sys.VmCode, bits: uint, offset: int, len: int): Error!void {
    ps := sys.PageSize()
    end := (offset + len) / ps
    var at := NextPage(bits, offset / ps, end, false)
    for at < end {
        stop := NextPage(bits, at, end, true)
        e := sys.VmCodeCommit(c, at * ps, (stop - at) * ps)
        if e != 0 {
            fail Os(code: e)
        }
        MarkPages(bits, at, stop - at, true)
        at = NextPage(bits, stop, end, false)
    }
}

// CodeDecommitRuns decommits each run of committed pages in [offset, offset
// + len), as CodeCommitRuns commits.
CodeDecommitRuns(c: &sys.VmCode, bits: uint, offset: int, len: int): Error!void {
    ps := sys.PageSize()
    end := (offset + len) / ps
    var at := NextPage(bits, offset / ps, end, true)
    for at < end {
        stop := NextPage(bits, at, end, false)
        e := sys.VmCodeDecommit(c, at * ps, (stop - at) * ps)
        if e != 0 {
            fail Os(code: e)
        }
        MarkPages(bits, at, stop - at, false)
        at = NextPage(bits, stop, end, true)
    }
}

/// Opens an exclusive write window into the region, returning a linear
/// CodeWriter borrowing self. On Windows and Linux no protection system call
/// is made: the separate writable view stays read-write (never executable)
/// while the executable view stays read-execute (never writable), and the
/// linear writer enforces exclusive write access; on arm64 macOS with
/// per-thread JIT write protection the calling thread switches to JIT write
/// mode (pthread_jit_write_protect_np(0)) while other threads remain in
/// execute mode; on x86_64 macOS and arm64 macOS fallback every committed page
/// switches from read-execute to read-write.
///
/// Fails with Os when the OS refuses; any pages already made writable before
/// the refusal are sealed again as far as the OS allows. O(1) on Windows,
/// Linux, and arm64 macOS with MAP_JIT; on x86_64 macOS and arm64 macOS
/// fallback O(Size / (64 pages)) bitmap words plus one system call per run of
/// committed pages; allocates nothing.
export CodeRegion.Edit(mut self): Error!CodeWriter from self {
    return try CodeOpen(self.c, self.bits, 0, self.n)
}

/// Opens an exclusive write window covering only `[offset, offset + len)`,
/// returning a linear CodeWriter borrowing self. Both offset and len must be
/// whole multiples of PageSize() within `[0, Size()]`, and every page in
/// `[offset, offset + len)` must already be committed. `len == 0` at a valid
/// page-aligned offset is a clean no-op that touches no page protections.
///
/// Unlike Edit, only the pages in `[offset, offset + len)` become writable on
/// targets with per-page mappings, and Done seals only that range;
/// `CodeWriter.Bytes()` returns a `len`-byte slice whose index 0 maps to
/// `offset` in the region, and `CodeWriter.Flush(rel_off, rel_len)` flushes
/// relative to `offset`. On arm64 macOS with per-thread MAP_JIT write
/// protection, JIT write mode is still per calling thread.
///
/// Fails with Misaligned when offset or len is negative, not a multiple of
/// PageSize(), or outside the region; fails with Os(487) when any page in
/// `[offset, offset + len)` is uncommitted; fails with Os when the OS
/// refuses protection. O(len / (64 pages)) bitmap words and O(1) system
/// calls; allocates nothing.
export CodeRegion.EditRange(mut self, offset: int, len: int): Error!CodeWriter from self {
    if !Inside(offset, len, self.n) {
        fail Misaligned
    }
    return try CodeOpenRange(self.c, self.bits, offset, len)
}

// CodeOpen opens a window over [offset, offset + len), whole pages of the
// region whose views are c and whose commit bitmap is at bits: on targets
// with per-page protections, each committed run in it becomes writable, and
// Done seals the runs committed then.
CodeOpen(c: sys.VmCode, bits: uint, offset: int, len: int): Error!CodeWriter {
    e := sys.VmCodeBeginWrite(&c)
    if e != 0 {
        fail Os(code: e)
    }
    if sys.VmCodePerPage(&c) {
        CodeProtect(&c, bits, offset, len, true) else err {
            CodeSeal(&c, bits, offset, len)
            sys.VmCodeEndWrite(&c)
            fail err
        }
    }
    return CodeWriter(c: c, bits: bits, off: offset, len: len, ranged: false)
}

// CodeOpenRange opens a window over [offset, offset + len), whole pages of
// the region, every one of them committed (else Os(487)); len 0 is a window
// that touches nothing.
CodeOpenRange(c: sys.VmCode, bits: uint, offset: int, len: int): Error!CodeWriter {
    if len == 0 {
        return CodeWriter(c: c, bits: bits, off: offset, len: 0, ranged: true)
    }
    ps := sys.PageSize()
    if !AllCommitted(bits, offset / ps, len / ps) {
        fail Os(code: 487)
    }
    e := sys.VmCodeBeginWrite(&c)
    if e != 0 {
        fail Os(code: e)
    }
    if sys.VmCodePerPage(&c) {
        ep := sys.VmCodeProtect(&c, offset, len, true)
        if ep != 0 {
            sys.VmCodeEndWrite(&c)
            fail Os(code: ep)
        }
    }
    return CodeWriter(c: c, bits: bits, off: offset, len: len, ranged: true)
}

// CodeProtect sets each run of committed pages in [offset, offset + len) of
// the views c to writable (true) or sealed (false); uncommitted pages stay
// inaccessible (and Windows refuses a protection change that spans one,
// 487). Stops at the first OS refusal.
CodeProtect(c: &sys.VmCode, bits: uint, offset: int, len: int, writable: bool): Error!void {
    ps := sys.PageSize()
    end := (offset + len) / ps
    var at := NextPage(bits, offset / ps, end, true)
    for at < end {
        stop := NextPage(bits, at, end, false)
        e := sys.VmCodeProtect(c, at * ps, (stop - at) * ps, writable)
        if e != 0 {
            fail Os(code: e)
        }
        at = NextPage(bits, stop, end, true)
    }
}

// CodeSeal seals each run of committed pages in [offset, offset + len) of
// the views c, continuing past any OS refusal so remaining committed runs
// are still sealed.
CodeSeal(c: &sys.VmCode, bits: uint, offset: int, len: int) {
    ps := sys.PageSize()
    end := (offset + len) / ps
    var at := NextPage(bits, offset / ps, end, true)
    for at < end {
        stop := NextPage(bits, at, end, false)
        _ = sys.VmCodeProtect(c, at * ps, (stop - at) * ps, false)
        at = NextPage(bits, stop, end, true)
    }
}

/// The window's writable bytes while this CodeWriter lives. What they hold
/// is seen through the executable view after Flush and Done. A write to a
/// page that is not committed faults. O(1); allocates nothing.
export CodeWriter.Bytes(mut self): mut []u8 from self {
    unsafe "the CodeWriter's region or slice is borrowed exclusively until Done; w + off spans len bytes of its writable view" {
        if self.len == 0 {
            return raw.SliceMut(self.c.w, 0)
        }
        return raw.SliceMut(raw.FromAddr[u8](raw.Addr(self.c.w) + Trunc[uint](self.off)), self.len)
    }
}

/// Makes the bytes written at [offset, offset + len) visible to execution:
/// FlushInstructionCache on Windows, sys_icache_invalidate on arm64 macOS,
/// data-cache clean and instruction-cache invalidate on arm64 Linux, and a
/// fence on x86_64 Linux and macOS, whose caches are coherent. Call it after
/// writing code and before Done. Offset is relative to the window (to the
/// edited range for EditRange, to the slice for a CodeSlice's Edit). A
/// range outside the writer window is clipped to it; on arm64 only
/// committed pages may be flushed. O(len / cache line) on arm64, O(1) on
/// x86_64; allocates nothing.
export CodeWriter.Flush(&self, offset: int, len: int) {
    unsafe "the CodeWriter's region or slice is borrowed exclusively until Done; the address lies inside its executable view [off, off + len), clipped below" {
        wn := self.len
        if wn == 0 {
            return
        }
        var o := offset
        var n := len
        if o < 0 {
            o = 0
        }
        if o > wn {
            o = wn
        }
        if n < 0 || n > wn - o {
            n = wn - o
        }
        if n == 0 {
            return
        }
        sys.VmFlush(raw.FromAddr[u8](raw.Addr(self.c.x) + Trunc[uint](self.off + o)), n)
    }
}

/// Closes the write window: zero system calls on Windows and Linux dual-mapped
/// regions; on x86_64 macOS and arm64 macOS fallback the affected committed
/// pages return to read-execute; on arm64 macOS with MAP_JIT the calling
/// thread's JIT write protection is re-enabled (pthread_jit_write_protect_np(1)
/// when no nested window remains).
///
/// Infallible so `defer w.Done()` works on every path; if the OS refuses a
/// page protection change, Done still attempts every remaining committed
/// run. O(1) on Windows, Linux, and arm64 macOS with MAP_JIT; on x86_64 macOS
/// and arm64 macOS fallback O(window / (64 pages)) bitmap words for Edit or
/// O(1) system call for EditRange; allocates nothing.
export CodeWriter.Done(self) {
    CodeWriter(c, bits, off, len, ranged) := self
    if ranged && len == 0 {
        return
    }
    if sys.VmCodePerPage(&c) {
        if !ranged {
            CodeSeal(&c, bits, off, len)
        } else {
            _ = sys.VmCodeProtect(&c, off, len, false)
        }
    }
    sys.VmCodeEndWrite(&c)
}

/// Registers unwind metadata in `[offset, offset + len)` of self's executable
/// view for runtime stack unwinding, panics and hardware fault backtraces.
///
/// Format by target:
/// - Windows (`x86_64-windows`): `.pdata` `RUNTIME_FUNCTION` entries (12
///   bytes each, RVA relative to `Entry(0)` via `RtlAddFunctionTable`).
///   `len` must be a positive multiple of 12 bytes.
/// - Linux and macOS (`x86_64` and `aarch64`): DWARF `.eh_frame` records
///   (`len > 0`; a trailing 4-byte zero CIE length is recommended on dynamic
///   Linux builds for `libgcc_s`). Registers with Mk's in-process unwinder
///   and calls `__register_frame` when dynamically available.
///
/// Fails with Misaligned if offset or len is negative, not 4-byte aligned on
/// offset, out of bounds, len <= 0 (or not a multiple of 12 on Windows);
/// Os(487) if any page in `[offset, offset + len)` is uncommitted;
/// OutOfMemory if unwind tracking allocation fails; Os or Unsupported if OS
/// registration fails. Callable only in unsafe (E1101).
export CodeRegion.RegisterUnwind(mut self, offset: int, len: int): Error!void {
    if offset < 0 || len <= 0 || (offset & 3) != 0 || offset > self.n || len > self.n - offset {
        fail Misaligned
    }
    if sys.UnwindsFrames && len % 12 != 0 {
        fail Misaligned
    }
    ps := sys.PageSize()
    first := offset / ps
    last := (offset + len - 1) / ps
    if !AllCommitted(self.bits, first, last - first + 1) {
        fail Os(code: 487)
    }
    x_base := raw.Addr(self.c.x)
    e := sys.VmCodeRegisterUnwind(x_base, self.n, offset, len)
    if e < 0 {
        fail OutOfMemory
    }
    if e != 0 {
        if e == 38 {
            fail Unsupported
        }
        fail Os(code: e)
    }
    if !sys.UnwindsFrames {
        if !rt.EhRegister(x_base, x_base + Trunc[uint](offset), len) {
            sys.VmCodeUnregisterUnwind(x_base)
            fail OutOfMemory
        }
    }
}

/// Unregisters all unwind tables registered on self by RegisterUnwind.
/// Safe when nothing is registered; Release also unregisters automatically.
/// Callable only in unsafe (E1101).
export CodeRegion.UnregisterUnwind(mut self) {
    x_base := raw.Addr(self.c.x)
    if !sys.UnwindsFrames {
        rt.EhUnregister(x_base)
    }
    sys.VmCodeUnregisterUnwind(x_base)
}

/// Unregisters any unwind metadata, removes the region from the fault path's
/// table, unmaps the region's view(s), and gives back its bitmaps. O(1)
/// system calls plus unwind cleanup; allocates nothing.
export CodeRegion.Release(self) {
    CodeRegion(c, n, bits, bitn) := self
    x_base := raw.Addr(c.x)
    if !sys.UnwindsFrames {
        rt.EhUnregister(x_base)
    }
    sys.VmCodeUnregisterUnwind(x_base)
    sys.CodeRegionRemove(x_base)
    sys.VmCodeFree(&c, n)
    unsafe "bits is the bitmaps' reservation CodeMake made, of bitn bytes, released once: Release takes the linear region" {
        sys.Release(raw.FromAddr[u8](bits), bitn)
    }
}
