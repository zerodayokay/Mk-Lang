// Why: std.atomic's Atomic128, a 16-byte word read and written whole, needs
// instructions no 8-byte atomic gives and that only inline assembly
// reaches, and std.atomic is not allowed unsafe code; its compare-exchange
// lives here, in std.core, which is.
//
// What: Atomic128Cas, Atomic128Load, Atomic128Swap and Atomic128Store, over
// a pair of raw.Atomic[u64] words that form one 16-byte block.
//
// How: the caller holds the two words, lo then hi, in an align(16) struct
// (std.atomic's Atomic128) and passes both; each operation checks that
// they are one aligned 16-byte block, lo first, before it touches them,
// and panics with code 1 otherwise. Every operation is a strong
// compare-exchange of the whole block: x86-64's lock cmpxchg16b, which is
// sequentially consistent whatever the order asked, and aarch64's
// exclusive pair loop, ldaxp and stlxp for every order but relaxed and
// ldxp and stxp for relaxed. An exclusive pair load is single-copy atomic
// only when the store-exclusive after it succeeds, so the loop also stores
// back the pair it read when the compare fails, and retries until that
// store succeeds. A load is a compare-exchange that writes back what the
// block holds; a store or swap retries the compare-exchange from the last
// pair read. The asm cannot run at compile time (E0901), so neither can
// these operations. The order o is std.atomic's Order value: 0 relaxed,
// 1 acquire, 2 release, 3 acq_rel, 4 seq_cst, 5 unordered.

import std.raw

// Atomic128Block is the address of the 16-byte block that wlo and whi
// form. It panics with code 1 unless wlo is 16-aligned and whi is the next
// word: the instructions below read and write all 16 bytes at that address.
// A reference to a packed struct's field can sit below the alignment its
// type promises, and the optimiser takes the address's low bits from that
// promise, so the check reads the address back from an asm move, whose
// result the optimiser cannot know.
Atomic128Block(wlo: &raw.Atomic[u64], whi: &raw.Atomic[u64]): *raw.Atomic[u64] {
    p := raw.Of(wlo)
    var a: uint = 0
    unsafe "the move copies one register to another and touches no memory" {
        asm("mov {a}, {p}", a: out(reg) a, p: in(reg) raw.Addr(p), options(nomem, nostack, preserves_flags))
    }
    if a % 16 != 0 || raw.Addr(raw.Of(whi)) != a + 8 {
        raw.Fail(1, "Atomic128: the two words are not one aligned 16-byte block")
    }
    return p
}

/// Sets the block (wlo, whi) to (nlo, nhi) if it holds (olo, ohi), as one
/// atomic step, and returns what it held: the swap happened exactly when
/// that is (olo, ohi). Strong: it never fails while the block holds (olo,
/// ohi). The read-modify-write is at least as strong as order o (0 to 4),
/// and the read of a failed compare at least as strong as f. wlo must be
/// 16-aligned and whi the word after it (panics with code 1 otherwise).
/// O(1) on x86-64; on aarch64 it retries while another core takes the
/// block's exclusive monitor.
export Atomic128Cas(
    wlo: &raw.Atomic[u64],
    whi: &raw.Atomic[u64],
    olo: u64,
    ohi: u64,
    nlo: u64,
    nhi: u64,
    const o: u8,
    const f: u8,
): (lo: u64, hi: u64) {
    p := Atomic128Block(wlo, whi)
    var lo := olo
    var hi := ohi
    if Target.arch == Arch.Arm64 {
        var vlo: u64 = 0
        var vhi: u64 = 0
        var st: u32 = 0
        if o == 0 && f == 0 {
            unsafe "the exclusive pair loop reads and writes only the 16 aligned bytes of the block Atomic128Block checked, two raw.Atomic words and so shared-mutable; x18, x19 and x29 are never named" {
                asm("1:\nldxp {vlo}, {vhi}, [{p}]\ncmp {vlo}, {lo}\nccmp {vhi}, {hi}, #0, eq\nb.ne 2f\nstxp {st:w}, {nlo}, {nhi}, [{p}]\ncbnz {st:w}, 1b\nb 3f\n2:\nstxp {st:w}, {vlo}, {vhi}, [{p}]\ncbnz {st:w}, 1b\n3:", vlo: out(reg) vlo, vhi: out(reg) vhi, st: out(reg) st, p: in(reg) p, lo: in(reg) lo, hi: in(reg) hi, nlo: in(reg) nlo, nhi: in(reg) nhi, options(nostack))
            }
        } else {
            unsafe "the exclusive pair loop reads and writes only the 16 aligned bytes of the block Atomic128Block checked, two raw.Atomic words and so shared-mutable; x18, x19 and x29 are never named" {
                asm("1:\nldaxp {vlo}, {vhi}, [{p}]\ncmp {vlo}, {lo}\nccmp {vhi}, {hi}, #0, eq\nb.ne 2f\nstlxp {st:w}, {nlo}, {nhi}, [{p}]\ncbnz {st:w}, 1b\nb 3f\n2:\nstlxp {st:w}, {vlo}, {vhi}, [{p}]\ncbnz {st:w}, 1b\n3:", vlo: out(reg) vlo, vhi: out(reg) vhi, st: out(reg) st, p: in(reg) p, lo: in(reg) lo, hi: in(reg) hi, nlo: in(reg) nlo, nhi: in(reg) nhi, options(nostack))
            }
        }
        return (lo: vlo, hi: vhi)
    }
    // cmpxchg16b takes the new pair in rcx:rbx, and rbx may not be named:
    // t carries the new lo in and the caller's rbx out and back, as the
    // reference's Cpuid does. The pointer sits in rsi, so it is never rbx.
    var t := nlo
    unsafe "lock cmpxchg16b reads and writes only the 16 aligned bytes of the block Atomic128Block checked, two raw.Atomic words and so shared-mutable, and rbx is restored before the asm ends" {
        asm("xchg {t}, rbx\nlock cmpxchg16b xmmword ptr [rsi]\nxchg {t}, rbx", t: inout(reg) t, inout("rax") lo, inout("rdx") hi, in("rcx") nhi, in("rsi") p, options(nostack))
    }
    return (lo, hi)
}

/// The pair the block (wlo, whi) holds, read as one atomic step, at least
/// as strong as order o (0, 1, 4 or 5). The read writes the same pair
/// back, so the block must be in writable memory, as for any write to a
/// raw.Atomic. O(1) on x86-64.
export Atomic128Load(
    wlo: &raw.Atomic[u64],
    whi: &raw.Atomic[u64],
    const o: u8,
): (lo: u64, hi: u64) {
    // A compare of (0, 0) that succeeds writes (0, 0) over (0, 0); one that
    // fails returns what the block holds. Either way it is unchanged.
    if o == 0 || o == 5 {
        return Atomic128Cas(wlo, whi, 0, 0, 0, 0, 0, 0)
    }
    return Atomic128Cas(wlo, whi, 0, 0, 0, 0, 4, 4)
}

/// Sets the block (wlo, whi) to (lo, hi) and returns what it held, as one
/// atomic step at least as strong as order o (0 to 4). Lock-free: it
/// retries only when another task changed the block in between.
export Atomic128Swap(
    wlo: &raw.Atomic[u64],
    whi: &raw.Atomic[u64],
    lo: u64,
    hi: u64,
    const o: u8,
): (lo: u64, hi: u64) {
    var cur := Atomic128Load(wlo, whi, 0)
    for {
        r := Atomic128Cas(wlo, whi, cur.lo, cur.hi, lo, hi, o, 0)
        if r.lo == cur.lo && r.hi == cur.hi {
            return r
        }
        cur = r
    }
}

/// Sets the block (wlo, whi) to (lo, hi) as one atomic step, at least as
/// strong as order o (0, 2, 4 or 5). Lock-free, as Atomic128Swap.
export Atomic128Store(wlo: &raw.Atomic[u64], whi: &raw.Atomic[u64], lo: u64, hi: u64, const o: u8) {
    if o == 5 {
        _ = Atomic128Swap(wlo, whi, lo, hi, 0)
    } else {
        _ = Atomic128Swap(wlo, whi, lo, hi, o)
    }
}
