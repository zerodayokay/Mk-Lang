// Why: a JIT compiles on background tasks while its program runs code it
// made earlier; each compiler task needs pages of the code space it alone
// may commit, decommit and write, while every task may still run the rest.
//
// What: CodeRegion.Split and CodeSlice (Entry, Commit, Decommit, Edit,
// EditRange, Done).
//
// How: Split borrows the region shared, so Entry and other Splits stay open
// while Edit, Commit, Decommit and Release, which take it mutably, wait for
// every slice to end. It claims the slice's pages in the region's claim
// bitmap, a word at a time by compare-and-swap, and refuses a range any of
// whose pages a live slice holds, so no two slices share a page. A slice is
// linear, so its pages stay claimed until Done gives them back; its methods
// take mut self, so a slice opens one CodeWriter at a time.

import std.raw
import std.sys

/// A claim on whole pages of a CodeRegion, made by CodeRegion.Split: only
/// its holder commits, decommits and writes those pages, and no other
/// CodeSlice holds any of them, so two tasks that each hold a slice emit
/// code at once without excluding each other, while any task runs code
/// anywhere in the region through Entry.
///
/// Linear: end it with Done, which gives its pages back to the region. It
/// borrows the region shared while live, so the region's Edit, Commit,
/// Decommit and Release wait for every slice to end. Send and Share: a
/// slice may go to the task that compiles into it, and tasks may read its
/// Entry through a &. Offsets its methods take are relative to the slice.
export linear view struct CodeSlice {
    c: sys.VmCode
    bits: uint
    claims: uint
    off: int
    len: int
}

// A CodeSlice changes only its own pages: their commit bits, their
// protections and, through a CodeWriter it opens under mut self, their
// bytes. Each OS call it makes on them is safe beside calls on other pages
// of the same mapping, from any thread, and its bitmap words are changed
// atomically, so it may move to another task: Send. Its &self methods only
// read fields that never change: Share. Only the raw view pointers in
// sys.VmCode stop the derivation.
unsafe impl Send for CodeSlice {}
unsafe impl Share for CodeSlice {}

/// Claims [offset, offset + len), whole pages inside the region, as a
/// CodeSlice. The pages keep their contents and commit state.
///
/// Fails with Misaligned for a range that is not whole pages inside the
/// region or is empty, and with Os(170) (Windows' ERROR_BUSY, the same code
/// on every target) when a live CodeSlice holds a page of the range; then
/// no page is claimed. O(len / (64 pages)) atomic bitmap words; no system
/// call; allocates nothing.
export CodeRegion.Split(&self, offset: int, len: int): Error!CodeSlice from self {
    if len == 0 || !Inside(offset, len, self.n) {
        fail Misaligned
    }
    ps := sys.PageSize()
    claims := self.bits + Trunc[uint](BitBytes(self.n))
    if !ClaimPages(claims, offset / ps, len / ps) {
        fail Os(code: 170)
    }
    return CodeSlice(c: self.c, bits: self.bits, claims, off: offset, len)
}

// ClaimPages sets the claim bits of pages [first, first + k) when none of
// them is set, a word at a time; when one is, it clears the bits it set and
// is false.
ClaimPages(claims: uint, first: int, k: int): bool {
    end := first + k
    var w := first / 64
    for w * 64 < end {
        m := RangeMask(w, first, end)
        word := BitWord(claims, w)
        // Edge: relaxed; the compare-and-swap below orders the claim.
        var old := word.LoadOrd(0)
        for {
            if old & m != 0 {
                if w * 64 > first {
                    UnclaimPages(claims, first, w * 64 - first)
                }
                return false
            }
            // Edge: acquire-release on success; pairs with UnclaimPages's
            // release, so the commit bits and bytes a slice's holder wrote
            // before Done are seen by the next holder of those pages.
            r := word.CasOrd(old, old | m, 3, 0, false)
            if r.ok {
                break
            }
            old = r.value
        }
        w += 1
    }
    return true
}

// UnclaimPages clears the claim bits of pages [first, first + k), a word
// at a time.
UnclaimPages(claims: uint, first: int, k: int) {
    end := first + k
    var w := first / 64
    for w * 64 < end {
        // Edge: release; pairs with ClaimPages's acquire-release.
        _ = BitWord(claims, w).AndOrd(~RangeMask(w, first, end), 2)
        w += 1
    }
}

/// The executable address of the byte at offset in the slice, as
/// CodeRegion.Entry gives it for the slice's offset in the region plus
/// offset. An offset outside the slice's len bytes panics with the bounds
/// code (2). O(1); allocates nothing.
export CodeSlice.Entry(&self, offset: int): uint {
    if offset < 0 || offset >= self.len {
        BadRange("CodeSlice.Entry: offset outside the slice")
    }
    return raw.Addr(self.c.x) + Trunc[uint](self.off + offset)
}

/// Commits [offset, offset + len) of the slice, as CodeRegion.Commit does,
/// while tasks run code in other pages of the region.
///
/// Fails with Misaligned for a range that is not whole pages inside the
/// slice, and Os when the OS refuses; the runs committed before it stay
/// committed. O(len / (64 pages)) bitmap words, plus one system call per
/// run of uncommitted pages (two on Linux; on Windows two per run of pages
/// in one OS state, plus one, and the pages Decommit took are zeroed:
/// O(len) for those); allocates nothing.
export CodeSlice.Commit(mut self, offset: int, len: int): Error!void {
    if len == 0 || !Inside(offset, len, self.len) {
        fail Misaligned
    }
    try CodeCommitRuns(&self.c, self.bits, self.off + offset, len)
}

/// Decommits [offset, offset + len) of the slice, as CodeRegion.Decommit
/// does: the pages lose their contents and all access until Commit takes
/// them again.
///
/// Fails with Misaligned for a range that is not whole pages inside the
/// slice, and Os when the OS refuses. O(len / (64 pages)) bitmap words,
/// plus three system calls per run of committed pages; touches no page and
/// allocates nothing.
export CodeSlice.Decommit(mut self, offset: int, len: int): Error!void {
    if len == 0 || !Inside(offset, len, self.len) {
        fail Misaligned
    }
    try CodeDecommitRuns(&self.c, self.bits, self.off + offset, len)
}

/// Opens an exclusive write window over the whole slice, as
/// CodeRegion.Edit does over a region: Bytes is the slice's len bytes,
/// index 0 at the slice's first byte, and Flush takes offsets in the
/// slice. A write to a page not committed faults. On x86_64 macOS and the
/// arm64 mprotect fallback only the slice's committed pages become
/// writable, and stop being executable, until Done.
///
/// Fails with Os when the OS refuses. O(1) on Windows, Linux and arm64 macOS
/// with MAP_JIT; elsewhere O(len / (64 pages)) bitmap words plus one system
/// call per run of committed pages; allocates nothing.
export CodeSlice.Edit(mut self): Error!CodeWriter from self {
    return try CodeOpen(self.c, self.bits, self.off, self.len)
}

/// Opens an exclusive write window over [offset, offset + len) of the
/// slice, as CodeRegion.EditRange does: every page of it committed, len 0 a
/// window that touches nothing.
///
/// Fails with Misaligned for a range that is not whole pages inside the
/// slice, Os(487) when a page of it is not committed, and Os when the OS
/// refuses. O(len / (64 pages)) bitmap words and O(1) system calls;
/// allocates nothing.
export CodeSlice.EditRange(mut self, offset: int, len: int): Error!CodeWriter from self {
    if !Inside(offset, len, self.len) {
        fail Misaligned
    }
    return try CodeOpenRange(self.c, self.bits, self.off + offset, len)
}

/// Ends the slice: its pages go back to the region, keeping their contents
/// and commit state, and a later Split may claim them. O(len / (64 pages))
/// atomic bitmap words; allocates nothing.
export CodeSlice.Done(self) {
    CodeSlice(claims, off, len, ..) := self
    ps := sys.PageSize()
    UnclaimPages(claims, off / ps, len / ps)
}
