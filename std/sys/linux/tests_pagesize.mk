// Why: Linux kernels run with 4 KiB, 16 KiB or 64 KiB pages (aarch64 has
// all three), and every mapping, guard page and stack layout std makes must
// follow the kernel's size, not a fixed 4 KiB.
// What: test blocks of std.sys on Linux: the AT_PAGESZ parse, the page
// rounding and the thread stack layouts at each page size, and live checks
// of PageSize, Reserve, GuardPage, GuardStack and joined threads.
// How: the layout helpers take the page size, so tables cover 4 KiB, 16 KiB
// and 64 KiB on any host; the live blocks compare PageSize with the probe
// and run the calls at the host's own size. Run by `mk test --std=std.sys
// --target x86_64-linux` (std/sys-linux_pagesize_test.go).

import std.core
import std.raw

// PsAux is AuxvPageSize over the first n of the words a, b, c, d, e, f.
PsAux(n: int, a: u64, b: u64, c: u64, d: u64, e: u64, f: u64): int {
    var w: [6]u64 = [a, b, c, d, e, f]
    return AuxvPageSize(w[..n])
}

test "PageSize AuxvPageSize reads AT_PAGESZ up to AT_NULL and refuses what is no page size" {
    Assert(PsAux(4, 6, 4096, 0, 0, 0, 0) == 4096)
    Assert(PsAux(6, 33, 0x7fff_0000, 6, 16384, 0, 0) == 16384)
    Assert(PsAux(4, 3, 0x40, 6, 65536, 0, 0) == 65536)
    Assert(PsAux(4, 6, 262144, 0, 0, 0, 0) == 262144)
    // Not a page size: below 4,096, not a power of two, 0, above PageMax.
    Assert(PsAux(4, 6, 2048, 0, 0, 0, 0) == 0)
    Assert(PsAux(4, 6, 12288, 0, 0, 0, 0) == 0)
    Assert(PsAux(4, 6, 0, 0, 0, 0, 0) == 0)
    Assert(PsAux(4, 6, 1 << 21, 0, 0, 0, 0) == 0)
    // AT_NULL ends the vector; a pair cut short is not read; nothing has
    // no AT_PAGESZ.
    Assert(PsAux(4, 0, 0, 6, 4096, 0, 0) == 0)
    Assert(PsAux(3, 25, 1, 6, 4096, 0, 0) == 0)
    Assert(PsAux(0, 6, 4096, 0, 0, 0, 0) == 0)
}

test "PageSize PageRoundTo, ThreadMapBytes and PthreadLayout follow 4, 16 and 64 KiB pages" {
    for page in [4096, 16384, 65536] {
        Assert(PageRoundTo(0, page) == 0)
        Assert(PageRoundTo(1, page) == page)
        Assert(PageRoundTo(page, page) == page)
        Assert(PageRoundTo(page + 1, page) == 2 * page)
        for stack in [
            1,
            16,
            4095,
            4096,
            4097,
            page - 1,
            page,
            page + 1,
            65536 + 16,
            1 << 20,
            (1 << 20) + 4096,
        ] {
            total := ThreadMapBytes(stack, page)
            // The mapping is whole pages: one guard page, then a stack of
            // at least stack bytes and less than a page more.
            Assert(total % page == 0)
            Assert(total - page >= stack && total - page < stack + page)
            for joinable in [false, true] {
                (size, prefix, usable) := PthreadLayout(stack, joinable, page)
                Assert(size % page == 0 && size >= stack && size < stack + page)
                Assert(prefix == if joinable { 2 * page } else { page })
                Assert(usable % page == 0)
                Assert(usable >= size + PthreadSlack && usable >= PthreadStackMin())
                Assert(usable < size + PthreadSlack + page || usable < PthreadStackMin() + page)
            }
        }
    }
}

test "PageSize is the kernel's, from /proc/self/auxv and from the mprotect probe alike" {
    ps := PageSize()
    Assert(PageValid(Cast[u64](ps)))
    Assert(PageFind() == ps)
    Assert(PageProbe() == ps)
    Assert(PageSize() == ps)
    if Target.arch == Arch.X64 {
        Assert(ps == 4096)
    }
}

test "PageSize Reserve aligns to the page, GuardPage and GuardStack take one page" {
    ps := PageSize()
    for size in [1, ps - 1, ps, ps + 1, 3 * ps] {
        for align in [1, 16, ps, 2 * ps] {
            p := Reserve(size, align)
            Assert(!raw.IsNull(p))
            a := raw.Addr(p)
            Assert(a % Trunc[uint](ps) == 0)
            Assert(a % Trunc[uint](if align > ps { align } else { ps }) == 0)
            n := PageRoundTo(size, ps)
            Assert(Commit(p, n))
            unsafe "the pages just committed" {
                raw.Write(raw.Offset(p, n - 1), 7)
                Assert(raw.Read(raw.Offset(p, n - 1)) == 7)
            }
            Release(p, n)
        }
    }
    p := Reserve(4 * ps, ps)
    Assert(!raw.IsNull(p) && Commit(p, 4 * ps))
    unsafe "pages of the reservation just made" {
        Assert(GuardPage(raw.Offset(p, ps)))
        // GuardStack is refused before Linux 6.13; either way the page at
        // 2 * ps is no longer the caller's to use, and the one above it is.
        _ = GuardStack(raw.Offset(p, 2 * ps))
        raw.Write(raw.Offset(p, 3 * ps), 9)
        Assert(raw.Read(raw.Offset(p, 3 * ps)) == 9)
        raw.Write(raw.Offset(p, ps - 1), 5)
        Assert(raw.Read(raw.Offset(p, ps - 1)) == 5)
    }
    Release(p, 4 * ps)
}

// PsBounds is what a joined thread saw: its stack bounds and the address
// of a local, written by the thread before it ends.
struct PsBounds {
    lo: uint
    hi: uint
    here: uint
}

PsRecord(arg: *u8) {
    var mark: u64 = 0
    b := ThreadStackBounds()
    unsafe "arg is the test's PsBounds, read only after the join" {
        rec := raw.PtrCast[u8, PsBounds](arg)
        (*rec).lo = b.lo
        (*rec).hi = b.hi
        (*rec).here = raw.Addr(raw.Of(&mark))
    }
}

test "PageSize a joined thread's stack is whole pages above a guard page, for sizes off a page boundary" {
    ps := PageSize()
    for stack in [
        1 << 16,
        (1 << 16) + 16,
        (1 << 16) + ps - 16,
        (1 << 16) + ps + 16,
        (1 << 20) + 16,
    ] {
        var b := Zero[PsBounds]()
        unsafe "b outlives the thread: it is joined below" {
            r := ThreadStartJoin(
                PsRecord,
                raw.PtrCast[PsBounds, u8](raw.OfMut(mut b)),
                (stack + 15) / 16 * 16,
            )
            Assert(r.err == core.SysErr.None)
            ThreadJoin(r.value)
        }
        Assert(b.lo != 0 && b.lo % Trunc[uint](ps) == 0 && b.hi % Trunc[uint](ps) == 0)
        Assert(b.hi - b.lo >= Trunc[uint](stack))
        Assert(b.lo < b.here && b.here < b.hi)
    }
}
