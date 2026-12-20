// Why: callers often allocate temporary scratch values inside a long-lived
// arena and want to release only what was allocated since a checkpoint,
// without resetting or freeing the whole arena.
//
// What: ArenaMark, Arena.Mark and Arena.Rewind.
//
// How: Mark snapshots the generation, current chunk, bump offset, next-chunk
// size, newest ordinary chunk and current aligned chunk (with its offset).
// Rewind validates that the mark belongs to the same arena and is still
// reachable in LIFO order, returns every chunk allocated after the mark to
// the chunk source, restores the aligned and ordinary chunk heads, and
// resets the bump cursor and next-chunk size. No body reads or makes an
// address, so compile-time evaluation runs the same code.

import std.raw

/// A saved bump-allocation position inside an Arena, returned by Arena.Mark
/// and restored in LIFO order by Arena.Rewind. Plain.
export struct ArenaMark {
    hdr: *ArenaHdr
    chunk: *Chunk
    used: u32
    next: u32
    generation: u64
    top_ord: *Chunk
    acur: *Chunk
    acur_used: int
}

/// Captures the arena's current allocation position for a later LIFO Rewind.
/// Reset and Trim invalidate the mark even if the same memory is reused.
/// O(1) in typical use. Allocates nothing.
export Arena.Mark(&self): ArenaMark {
    h := self.hdr
    unsafe "hdr is this arena's live header, alive while self is" {
        head := (*h).chunks
        var acur := raw.Null[Chunk]()
        var acur_used := 0
        var top_ord := head
        if IsAlignedCur(head) {
            acur = head
            acur_used = (*raw.PtrCast[Chunk, AlignedChunk](head)).used
            top_ord = (*head).prev
        }
        var cur := raw.Null[Chunk]()
        var c := top_ord
        for !raw.IsNull(c) {
            if ChunkShift(c) == 0 && IsCurrent(h, c) {
                cur = c
                break
            }
            c = (*c).prev
        }
        return ArenaMark(
            hdr: h,
            chunk: cur,
            used: Cast[u32]((*h).used),
            next: (*h).next,
            generation: (*h).generation,
            top_ord,
            acur,
            acur_used,
        )
    }
}

/// Ends every loan of the arena and rewinds its bump position back to mark,
/// returning all chunks allocated after mark to the chunk source. Marks must
/// be rewound in LIFO order before Reset or Trim. A mark from another arena
/// or a stale mark panics (code 8). O(chunks allocated since mark).
/// Allocates nothing.
export Arena.Rewind(mut self, mark: ArenaMark) ends self {
    h := self.hdr
    unsafe "hdr is this arena's live header; nothing borrows the arena now" {
        if !raw.Same(mark.hdr, h) {
            raw.Fail(8, "Arena.Rewind: mark belongs to a different arena")
        }
        // Check the generation before following any saved chunk pointers.
        if mark.generation != (*h).generation {
            raw.Fail(8, "Arena.Rewind: stale or invalid mark")
        }
        head := (*h).chunks
        if raw.IsNull(mark.top_ord) {
            if !raw.IsNull(head) || int(mark.used) > (*h).used {
                raw.Fail(8, "Arena.Rewind: stale or invalid mark")
            }
            (*h).used = int(mark.used)
            (*h).next = mark.next
            return
        }
        var found_top := false
        var found_acur := raw.IsNull(mark.acur)
        var scan := head
        for !raw.IsNull(scan) {
            if !found_acur && raw.Same(scan, mark.acur) {
                found_acur = true
            }
            if raw.Same(scan, mark.top_ord) {
                found_top = true
                break
            }
            scan = (*scan).prev
        }
        if !found_top || !found_acur {
            raw.Fail(8, "Arena.Rewind: stale or invalid mark")
        }
        if !raw.IsNull(mark.chunk) && IsCurrent(h, mark.chunk) && int(mark.used) > (*h).used {
            raw.Fail(8, "Arena.Rewind: stale or invalid mark")
        }
        if !raw.IsNull(mark.acur) && raw.Same(
            head,
            mark.acur,
        ) && mark.acur_used > (*raw.PtrCast[Chunk, AlignedChunk](mark.acur)).used {
            raw.Fail(8, "Arena.Rewind: stale or invalid mark")
        }
        a := &*(*h).src
        var c := head
        for !raw.IsNull(c) && !raw.Same(c, mark.top_ord) {
            prev := (*c).prev
            if raw.IsNull(mark.acur) || !raw.Same(c, mark.acur) {
                if ChunkShift(c) != 0 {
                    FreeAligned(a, c)
                } else {
                    size := (*c).size
                    FreeBytes(a, raw.PtrCast[Chunk, u8](c), size, ChunkSrc(h))
                }
            }
            c = prev
        }
        if !raw.IsNull(mark.acur) {
            ac := raw.PtrCast[Chunk, AlignedChunk](mark.acur)
            (*ac).prev = mark.top_ord
            (*ac).size = (*ac).size | CurBit
            (*ac).used = mark.acur_used
            (*h).chunks = mark.acur
        } else {
            (*h).chunks = mark.top_ord
        }
        if !raw.IsNull(mark.chunk) {
            UseChunk(h, mark.chunk)
        }
        (*h).used = int(mark.used)
        (*h).next = mark.next
    }
}
