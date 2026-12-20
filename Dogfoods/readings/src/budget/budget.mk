// Why: some recording devices can return memory to their host but may
// request only a fixed total number of bytes per batch. Freeing a block
// cannot refund that allowance.
// What: a synchronous, per-command allocator that charges successful
// requests and checks that the caller returned all blocks.
// How: forward each request to the source, refuse resize in place and
// retain only counters after the callback. No allocator escapes this call.

import std.raw
import std.mem

struct Counter {
    source: &Alloc
    left: Cell[int]
    live: Cell[int]
}

Take(ctx: *u8, n: int, alignment: int): *u8 {
    unsafe "ctx is the Counter owned by With, whose source outlives this synchronous callback" {
        c := &*raw.PtrCast[u8, Counter](ctx)
        if n < 0 || n > c.left.Load() { return raw.Null[u8]() }
        p := c.source.Bytes(n, alignment)
        if !raw.IsNull(p) {
            c.left.Store(c.left.Load() - n)
            c.live.Store(c.live.Load() + 1)
        }
        return p
    }
}

Resize(ctx: *u8, p: *u8, old: int, next: int, alignment: int): bool {
    return false
}

Give(ctx: *u8, p: *u8, n: int, alignment: int) {
    unsafe "the source allocated p with this size and alignment, and the live counter is private to the synchronous callback" {
        c := &*raw.PtrCast[u8, Counter](ctx)
        c.source.FreeBytes(p, n, alignment)
        c.live.Store(c.live.Load() - 1)
    }
}

const Table = mem.AllocTable(alloc: Take, resize: Resize, free: Give)

export With(source: &Alloc, limit: int, const body: fn(&Alloc)) {
    state := Counter(source, left: Cell[int].New(limit), live: Cell[int].New(0))
    unsafe "state and table outlive the local allocator, whose address is lent only for body and whose blocks are freed before return" {
        alloc := mem.Custom(raw.PtrCast[Counter, u8](raw.Of(&state)), &Table)
        body(&alloc)
        Assert(state.live.Load() == 0 && state.left.Load() >= 0)
    }
}
