// Why: compile-time evaluation and code generators need an Arena backed by
// evaluator memory rather than the OS heap, running the same Arena code
// without reading or constructing raw addresses.
//
// What: EvalPageAlloc, EvalPageFree, EvalPageTable, EvalPageAllocEntry,
// EvalPageResizeEntry, EvalPageFreeEntry, MakeEvalArena and Evaluating.
//
// How: the evaluator calls MakeEvalArena once per evaluation for EvalArena()
// and Gen.Arena(), and intercepts EvalPageAlloc, EvalPageFree and Evaluating
// by key. The Heap record and Arena value sit in evaluation pages that live
// until the evaluation ends; natively the page hooks panic because EvalArena()
// is legal only during compile-time evaluation.

import std.raw

// The page source's allocate: size bytes, zero-filled, aligned to
// ChunkAlign; null when size is negative.
EvalPageAlloc(size: int): *u8 {
    raw.Fail(8, "EvalPageAlloc runs only at compile time")
    return raw.Null[u8]()
}

// The page source's free of a block EvalPageAlloc gave, with its size.
EvalPageFree(p: *u8, size: int) {
    raw.Fail(8, "EvalPageFree runs only at compile time")
}

// The Heap table under an evaluation's arena: alloc and free are the page
// source's, resize never grows in place (the arena does not call it).
const EvalPageTable = AllocTable(
    alloc: EvalPageAllocEntry,
    resize: EvalPageResizeEntry,
    free: EvalPageFreeEntry,
)

// Any power of two up to MaxAlign, like ArenaAllocEntry: evaluation
// memory has no addresses, so an alignment cannot be observed there and
// every block serves it; an aligned chunk's bytes start at an offset that is
// a multiple of its alignment, which is all the arena relies on.
EvalPageAllocEntry(ctx: *u8, size: int, align: int): *u8 {
    if size < 0 || align <= 0 || align > MaxAlign || (align & (align - 1)) != 0 {
        return raw.Null[u8]()
    }
    return EvalPageAlloc(size)
}

EvalPageResizeEntry(ctx: *u8, p: *u8, old: int, new: int, align: int): bool {
    return false
}

EvalPageFreeEntry(ctx: *u8, p: *u8, size: int, align: int) {
    if !raw.IsNull(p) {
        EvalPageFree(p, size)
    }
}

// Config.EvalArena: a Heap over the page source, an Arena on it, both in
// pages of their own, and the arena's reference. An evaluation out of memory
// stops at its step limit before a page fails, so a null page is a panic.
MakeEvalArena(): &Arena {
    unsafe "fresh evaluation pages, written once and never freed: they live until the evaluation ends" {
        hp := raw.PtrCast[u8, Heap](EvalPageAlloc(SizeOf[Heap]()))
        if raw.IsNull(hp) {
            raw.Fail(8, "MakeEvalArena: no page")
        }
        raw.Write(hp, MakeHeap(raw.Null[u8](), raw.Of(&EvalPageTable)))
        ar := Arena.New(&*hp) else {
            raw.Fail(8, "MakeEvalArena: no page")
        }
        ap := raw.PtrCast[u8, Arena](EvalPageAlloc(SizeOf[Arena]()))
        if raw.IsNull(ap) {
            ar.Free()
            raw.Fail(8, "MakeEvalArena: no page")
        }
        raw.Write(ap, ar)
        return &*ap
    }
}

// Evaluating reports whether a compile-time evaluation runs the caller.
// The evaluator replaces it by key (Config.Evaluating) with true; natively it is false. Every arena an
// evaluation reaches, MakeEvalArena's, a Sub, an Arena.NewIn over any Alloc
// in evaluation memory, holds memory that becomes static data aligned to
// its type only, so SliceAligned asks this and not the arena.
// O(1).
Evaluating(): bool {
    return false
}
