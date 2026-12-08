// Why: JIT code registered via vm.CodeRegion.RegisterUnwind on ELF and Mach-O
// targets needs in-process DWARF .eh_frame unwinding so panics and hardware
// faults walk cleanly through JIT frames even with frame pointers off or in
// static Linux builds without libgcc_s.
//
// What: EhRegister, EhUnregisterImpl, EhStepTest, and JitBacktraceWalk wired
// into std/rt/backtrace.mk on first registration.
//
// How: lock-free growable OS-page slab chunks guarded by seqlock state words
// store (region_base, start, end) entries so async fault handlers and panic walks
// read registered .eh_frame tables with zero locks and zero heap allocation.
// A reader pins each record in a hazard slot before it parses the record's
// table, and a writer taking a record out of the live state waits until no
// slot pins it, so a table is never read after EhUnregisterImpl returns and
// its owner unmaps it.

import std.raw
import std.sys

const EhChunkPage: int = 4096
const EhSlots: int = 63
const EhPins: int = 64

// Record state word low 2 bits: 0 free, 1 claimed, 2 live, 3 removing; the
// bits above count the record's changes. Registering adds 1 then 1 (free,
// claimed, live), unregistering 1 then 2 (live, removing, free), and
// registering a live record's table again 1 then 3 (live, removing, live).
struct EhChunk {
    next: uint
    pad: uint
    st: [63]u64
    base: [63]u64
    start: [63]u64
    end: [63]u64
}

// EhState's pins are the readers' hazard slots: 0 free, 1 claimed by a
// reader that pins nothing yet, else the EhRecordId of the record whose
// table the reader may be parsing.
struct EhState {
    mu: raw.Atomic[u32]
    head: raw.Atomic[uint]
    pins: [64]u64
}

var EhTables: EhState = EhState(mu: raw.Atomic[u32].New(0), head: raw.Atomic[uint].New(0), pins: [0; 64])

EhChunkPtr(addr: uint): *EhChunk {
    unsafe "addr is a committed EhChunk slab" {
        return raw.PtrCast[u8, EhChunk](raw.FromAddr[u8](addr))
    }
}

EhChunkNext(addr: uint): &raw.Atomic[uint] {
    unsafe "EhChunk.next at offset 0 has raw.Atomic[uint]'s layout" {
        return &*raw.PtrCast[u8, raw.Atomic[uint]](raw.FromAddr[u8](addr))
    }
}

EhWord(addr: uint, field: int, k: int): &raw.Atomic[u64] {
    unsafe "EhChunk fields have raw.Atomic[u64]'s layout, and every access is atomic" {
        c := EhChunkPtr(addr)
        p := if field == 0 {
            raw.Of(&(*c).base[k])
        } else if field == 1 {
            raw.Of(&(*c).start[k])
        } else if field == 2 {
            raw.Of(&(*c).end[k])
        } else {
            raw.Of(&(*c).st[k])
        }
        return &*raw.PtrCast[u64, raw.Atomic[u64]](p)
    }
}

EhPin(k: int): &raw.Atomic[uint] {
    unsafe "EhTables is static; pins elements have raw.Atomic[uint]'s layout" {
        return &*raw.PtrCast[u64, raw.Atomic[uint]](raw.Of(&EhTables.pins[k]))
    }
}

// EhRecordId names record k of the chunk at addr in a pin: chunks are
// page-aligned and k < EhSlots, so it is neither 0 nor 1 and unique.
EhRecordId(addr: uint, k: int): uint {
    return addr + Trunc[uint](k)
}

// EhPinClaim takes a free hazard slot, yielding the thread while every slot
// is taken; a holder releases its slot within one table scan.
EhPinClaim(): int {
    for {
        for k in 0..EhPins {
            // Edge: seq_cst; claims slot k with 1, which pins no record.
            if EhPin(k).Load() == 0 && EhPin(k).Cas(0, 1) {
                return k
            }
        }
        sys.ThreadYield()
    }
}

// EhPinEnd frees hazard slot k after its reader's last read of a table.
EhPinEnd(k: int) {
    // Edge: seq_cst; ends the pin EhWaitUnpinned waits on.
    EhPin(k).Store(0)
}

// EhWaitUnpinned waits until no hazard slot pins record id. The caller has
// just moved the record out of the live state, so a reader that pins it
// from now on fails its validation and moves on.
EhWaitUnpinned(id: uint) {
    for k in 0..EhPins {
        // Edge: seq_cst; follows the caller's Cas of the state word in S, so a
        // reader whose validating load saw the record live has stored its pin
        // before this load and is waited for.
        for EhPin(k).Load() == id {
            sys.ThreadYield()
        }
    }
}

/// EhRegister records a DWARF `.eh_frame` byte slice `[start, start + len)`
/// belonging to the code region starting at x_base and installs std.rt's JIT
/// unwinder hooks. Registering the same x_base and start again replaces the
/// slice's end. Returns true on success, false on allocation failure.
export EhRegister(x_base: uint, start: uint, len: int): bool {
    if len <= 0 {
        return false
    }
    end := start + Trunc[uint](len)
    SetJitUnwindHooks(JitBacktraceWalk, EhUnregisterImpl)
    Lock(&EhTables.mu)
    defer Unlock(&EhTables.mu)
    var free_addr: uint = 0
    var free_idx: int = -1
    // Edge: seq_cst under EhTables.mu; pairs with wait-free readers loading EhTables.head.
    var cur := EhTables.head.Load()
    var prev: uint = 0
    for cur != 0 {
        for k in 0..EhSlots {
            s := EhWord(cur, 3, k).Load()
            if s & 3 == 2 && EhWord(cur, 0, k).Load() == u64(x_base) && EhWord(cur, 1, k).Load() == u64(start) {
                // Edge: seq_cst; takes the record out of live before its end changes.
                if EhWord(cur, 3, k).Cas(s, s + 1) {
                    EhWaitUnpinned(EhRecordId(cur, k))
                    EhWord(cur, 2, k).Store(u64(end))
                    // Edge: seq_cst; republishes the record live with its new end.
                    EhWord(cur, 3, k).Store(s + 4)
                    return true
                }
            }
            if s & 3 == 0 && free_addr == 0 {
                free_addr = cur
                free_idx = k
            }
        }
        prev = cur
        // Edge: seq_cst under EhTables.mu; pairs with EhChunkNext Store below.
        // Edge: seq_cst; wait-free traversal of chunk list published under EhTables.mu.
        cur = EhChunkNext(cur).Load()
    }
    if free_addr == 0 {
        pg := sys.PageSize()
        sz := if pg > EhChunkPage { pg } else { EhChunkPage }
        p := sys.Reserve(sz, pg)
        if raw.IsNull(p) {
            return false
        }
        if !sys.Commit(p, sz) {
            sys.Release(p, sz)
            return false
        }
        free_addr = raw.Addr(p)
        free_idx = 0
        if prev == 0 {
            // Edge: seq_cst; wait-free readers load EhTables.head first.
            EhTables.head.Store(free_addr)
        } else {
            EhChunkNext(prev).Store(free_addr)
        }
    }
    s := EhWord(free_addr, 3, free_idx).Load()
    EhWord(free_addr, 3, free_idx).Store(s + 1)
    EhWord(free_addr, 0, free_idx).Store(u64(x_base))
    EhWord(free_addr, 1, free_idx).Store(u64(start))
    EhWord(free_addr, 2, free_idx).Store(u64(end))
    // Edge: seq_cst; publishes (base, start, end) to readers checking st.
    EhWord(free_addr, 3, free_idx).Store(s + 2)
    return true
}

// EhUnregisterImpl removes all `.eh_frame` entries associated with x_base and
// returns once no lookup still reads their tables, so the caller may unmap
// them. Spins, yielding the thread, while a lookup holds one.
EhUnregisterImpl(x_base: uint) {
    Lock(&EhTables.mu)
    defer Unlock(&EhTables.mu)
    // Edge: seq_cst under EhTables.mu; pairs with wait-free readers of EhTables.head/next.
    var cur := EhTables.head.Load()
    for cur != 0 {
        for k in 0..EhSlots {
            s := EhWord(cur, 3, k).Load()
            // Edge: seq_cst; the Cas takes the record out of live before the wait.
            if s & 3 == 2 && EhWord(cur, 0, k).Load() == u64(x_base) && EhWord(cur, 3, k).Cas(s, s + 1) {
                EhWaitUnpinned(EhRecordId(cur, k))
                EhWord(cur, 0, k).Store(0)
                EhWord(cur, 1, k).Store(0)
                EhWord(cur, 2, k).Store(0)
                EhWord(cur, 3, k).Store(s + 2)
            }
        }
        // Edge: seq_cst under EhTables.mu; follows linked chunk pointer published by EhRegister.
        // Edge: seq_cst; wait-free traversal of chunk list published under EhTables.mu.
        cur = EhChunkNext(cur).Load()
    }
}

EhTablesHead(): uint {
    // Edge: seq_cst; wait-free entry load pairing with EhRegister's Store.
    return EhTables.head.Load()
}

// DWARF constants and bounded CFA state.
const DwMaxRegs: int = 33
const DwSaveDepth: int = 4

// Register rule kinds: 0 same/unchanged, 1 offset(CFA+val), 2 val_offset(CFA+val),
// 3 register(val), 4 undefined.
const RuleSame: u8 = 0
const RuleOffset: u8 = 1
const RuleValOffset: u8 = 2
const RuleRegister: u8 = 3
const RuleUndefined: u8 = 4

struct CfaFrame {
    cfa_reg: int
    cfa_off: i64
    rule: [33]u8
    val: [33]i64
}

struct CfaState {
    cur: CfaFrame
    cie: CfaFrame
    stack: [4]CfaFrame
    sp_top: int
    code_align: u64
    data_align: i64
    ra_reg: int
    fde_enc: u8
    has_z: bool
    cie_insns_start: uint
    cie_insns_end: uint
}

ZeroFrame(): CfaFrame {
    return CfaFrame(cfa_reg: 0, cfa_off: 0, rule: [0; 33], val: [0; 33])
}

struct EhCur {
    pos: uint
    lim: uint
}

EhCur.U8(mut self): ?u8 {
    if self.pos + 1 > self.lim {
        return none
    }
    unsafe "self.pos..self.pos+1 lies inside the bounded .eh_frame slice" {
        b := raw.Read(raw.FromAddr[u8](self.pos))
        self.pos += 1
        return some(b)
    }
}

EhCur.U16(mut self): ?u16 {
    if self.pos + 2 > self.lim {
        return none
    }
    unsafe "self.pos..self.pos+2 lies inside the bounded .eh_frame slice" {
        v := raw.ReadUnaligned(raw.FromAddr[u16](self.pos))
        self.pos += 2
        return some(v)
    }
}

EhCur.U32(mut self): ?u32 {
    if self.pos + 4 > self.lim {
        return none
    }
    unsafe "self.pos..self.pos+4 lies inside the bounded .eh_frame slice" {
        v := raw.ReadUnaligned(raw.FromAddr[u32](self.pos))
        self.pos += 4
        return some(v)
    }
}

EhCur.U64(mut self): ?u64 {
    if self.pos + 8 > self.lim {
        return none
    }
    unsafe "self.pos..self.pos+8 lies inside the bounded .eh_frame slice" {
        v := raw.ReadUnaligned(raw.FromAddr[u64](self.pos))
        self.pos += 8
        return some(v)
    }
}

EhCur.ULEB(mut self): ?u64 {
    var out: u64 = 0
    var shift: u64 = 0
    for _ in 0..10 {
        b := self.U8() else { return none }
        out |= u64(b & 0x7F) << shift
        if (b & 0x80) == 0 {
            return some(out)
        }
        shift += 7
    }
    return none
}

EhCur.SLEB(mut self): ?i64 {
    var out: u64 = 0
    var shift: u64 = 0
    for _ in 0..10 {
        b := self.U8() else { return none }
        out |= u64(b & 0x7F) << shift
        shift += 7
        if (b & 0x80) == 0 {
            if shift < 64 && (b & 0x40) != 0 {
                out |= ~((u64(1) << shift) - 1)
            }
            return some(Trunc[i64](out))
        }
    }
    return none
}

EhCur.Encoded(mut self, enc: u8, apply_base: bool): ?u64 {
    fmt := enc & 0x0F
    if fmt == 0x0F {
        return some(0)
    }
    field_at := self.pos
    var val: u64 = 0
    match fmt {
        0x00 | 0x04 {
            val = self.U64() else { return none }
        }
        0x01 {
            val = self.ULEB() else { return none }
        }
        0x02 {
            x := self.U16() else { return none }
            val = u64(x)
        }
        0x03 {
            x := self.U32() else { return none }
            val = u64(x)
        }
        0x09 {
            x := self.SLEB() else { return none }
            val = Trunc[u64](x)
        }
        0x0A {
            x := self.U16() else { return none }
            val = Trunc[u64](i64(Trunc[i16](x)))
        }
        0x0B {
            x := self.U32() else { return none }
            val = Trunc[u64](i64(Trunc[i32](x)))
        }
        0x0C {
            val = self.U64() else { return none }
        }
        _ {
            return none
        }
    }
    if apply_base {
        app := enc & 0x70
        if app == 0x10 {
            val = u64(field_at) +% val
        }
    }
    return some(val)
}

ParseCie(cie_ptr: uint, table_start: uint, table_end: uint, st: mut CfaState): bool {
    if cie_ptr < table_start || cie_ptr + 12 > table_end {
        return false
    }
    var hdr := EhCur(pos: cie_ptr, lim: cie_ptr + 4)
    len := hdr.U32() else { return false }
    if len == 0 || len == 0xFFFF_FFFF {
        return false
    }
    cie_end := cie_ptr + 4 + Trunc[uint](len)
    if cie_end > table_end || cie_end < cie_ptr + 12 {
        return false
    }
    var c := EhCur(pos: cie_ptr + 4, lim: cie_end)
    id := c.U32() else { return false }
    if id != 0 {
        return false
    }
    ver := c.U8() else { return false }
    if ver != 1 && ver != 3 && ver != 4 {
        return false
    }
    aug_start := c.pos
    var aug_end := aug_start
    for {
        b := c.U8() else { return false }
        if b == 0 {
            break
        }
        aug_end += 1
    }
    if ver >= 4 {
        _ = c.U8() else { return false }
        _ = c.U8() else { return false }
    }
    ca := c.ULEB() else { return false }
    da := c.SLEB() else { return false }
    if ca == 0 {
        return false
    }
    var ra: int = 0
    if ver == 1 {
        r := c.U8() else { return false }
        ra = int(r)
    } else {
        r := c.ULEB() else { return false }
        ra = Trunc[int](r)
    }
    if ra < 0 || ra >= DwMaxRegs {
        return false
    }
    st.code_align = ca
    st.data_align = da
    st.ra_reg = ra
    st.fde_enc = 0x00
    st.has_z = false
    if aug_end > aug_start {
        var first_z: u8 = 0
        unsafe "aug_start lies within the parsed CIE" {
            first_z = raw.Read(raw.FromAddr[u8](aug_start))
        }
        if first_z == 122 {
            st.has_z = true
            alen := c.ULEB() else { return false }
            z_end := c.pos + Trunc[uint](alen)
            if z_end > cie_end {
                return false
            }
            var zc := EhCur(pos: c.pos, lim: z_end)
            var ap := aug_start + 1
            for ap < aug_end {
                var ch: u8 = 0
                unsafe "ap lies within the parsed CIE augmentation string" {
                    ch = raw.Read(raw.FromAddr[u8](ap))
                }
                ap += 1
                if ch == 82 {
                    st.fde_enc = zc.U8() else { return false }
                } else if ch == 76 {
                    _ = zc.U8() else { return false }
                } else if ch == 80 {
                    pe := zc.U8() else { return false }
                    _ = zc.Encoded(pe, true) else { return false }
                }
            }
            c.pos = z_end
        }
    }
    st.cie_insns_start = c.pos
    st.cie_insns_end = cie_end
    return true
}

ExecCfaInsns(start: uint, end: uint, init_loc: uint, limit_pc: uint, is_cie: bool, st: mut CfaState): bool {
    var c := EhCur(pos: start, lim: end)
    var loc := init_loc
    for c.pos < end {
        op := c.U8() else { return false }
        hi := op >> 6
        lo := op & 0x3F
        if hi == 1 {
            nloc := loc + Trunc[uint](u64(lo) * st.code_align)
            if !is_cie && nloc > limit_pc {
                return true
            }
            loc = nloc
            continue
        }
        if hi == 2 {
            off := c.ULEB() else { return false }
            r := int(lo)
            if r < DwMaxRegs {
                st.cur.rule[r] = RuleOffset
                st.cur.val[r] = Trunc[i64](off) * st.data_align
            }
            continue
        }
        if hi == 3 {
            r := int(lo)
            if r < DwMaxRegs {
                st.cur.rule[r] = st.cie.rule[r]
                st.cur.val[r] = st.cie.val[r]
            }
            continue
        }
        match op {
            0x00 {}
            0x01 {
                nl := c.Encoded(st.fde_enc, true) else { return false }
                if !is_cie && Trunc[uint](nl) > limit_pc {
                    return true
                }
                loc = Trunc[uint](nl)
            }
            0x02 {
                d := c.U8() else { return false }
                nloc := loc + Trunc[uint](u64(d) * st.code_align)
                if !is_cie && nloc > limit_pc {
                    return true
                }
                loc = nloc
            }
            0x03 {
                d := c.U16() else { return false }
                nloc := loc + Trunc[uint](u64(d) * st.code_align)
                if !is_cie && nloc > limit_pc {
                    return true
                }
                loc = nloc
            }
            0x04 {
                d := c.U32() else { return false }
                nloc := loc + Trunc[uint](u64(d) * st.code_align)
                if !is_cie && nloc > limit_pc {
                    return true
                }
                loc = nloc
            }
            0x05 {
                r := c.ULEB() else { return false }
                off := c.ULEB() else { return false }
                ri := Trunc[int](r)
                if ri >= 0 && ri < DwMaxRegs {
                    st.cur.rule[ri] = RuleOffset
                    st.cur.val[ri] = Trunc[i64](off) * st.data_align
                }
            }
            0x06 {
                r := c.ULEB() else { return false }
                ri := Trunc[int](r)
                if ri >= 0 && ri < DwMaxRegs {
                    st.cur.rule[ri] = st.cie.rule[ri]
                    st.cur.val[ri] = st.cie.val[ri]
                }
            }
            0x07 {
                r := c.ULEB() else { return false }
                ri := Trunc[int](r)
                if ri >= 0 && ri < DwMaxRegs {
                    st.cur.rule[ri] = RuleUndefined
                    st.cur.val[ri] = 0
                }
            }
            0x08 {
                r := c.ULEB() else { return false }
                ri := Trunc[int](r)
                if ri >= 0 && ri < DwMaxRegs {
                    st.cur.rule[ri] = RuleSame
                    st.cur.val[ri] = 0
                }
            }
            0x09 {
                r1 := c.ULEB() else { return false }
                r2 := c.ULEB() else { return false }
                ri := Trunc[int](r1)
                if ri >= 0 && ri < DwMaxRegs {
                    st.cur.rule[ri] = RuleRegister
                    st.cur.val[ri] = Trunc[i64](r2)
                }
            }
            0x0A {
                if st.sp_top < DwSaveDepth {
                    st.stack[st.sp_top] = st.cur
                    st.sp_top += 1
                }
            }
            0x0B {
                if st.sp_top > 0 {
                    st.sp_top -= 1
                    st.cur = st.stack[st.sp_top]
                }
            }
            0x0C {
                r := c.ULEB() else { return false }
                off := c.ULEB() else { return false }
                ri := Trunc[int](r)
                if ri >= 0 && ri < DwMaxRegs {
                    st.cur.cfa_reg = ri
                    st.cur.cfa_off = Trunc[i64](off)
                }
            }
            0x0D {
                r := c.ULEB() else { return false }
                ri := Trunc[int](r)
                if ri >= 0 && ri < DwMaxRegs {
                    st.cur.cfa_reg = ri
                }
            }
            0x0E {
                off := c.ULEB() else { return false }
                st.cur.cfa_off = Trunc[i64](off)
            }
            0x10 {
                elen := c.ULEB() else { return false }
                if c.pos + Trunc[uint](elen) > end {
                    return false
                }
                c.pos += Trunc[uint](elen)
            }
            0x11 {
                r := c.ULEB() else { return false }
                off := c.SLEB() else { return false }
                ri := Trunc[int](r)
                if ri >= 0 && ri < DwMaxRegs {
                    st.cur.rule[ri] = RuleOffset
                    st.cur.val[ri] = off * st.data_align
                }
            }
            0x12 {
                r := c.ULEB() else { return false }
                off := c.SLEB() else { return false }
                ri := Trunc[int](r)
                if ri >= 0 && ri < DwMaxRegs {
                    st.cur.cfa_reg = ri
                    st.cur.cfa_off = off * st.data_align
                }
            }
            0x13 {
                off := c.SLEB() else { return false }
                st.cur.cfa_off = off * st.data_align
            }
            0x14 {
                r := c.ULEB() else { return false }
                off := c.ULEB() else { return false }
                ri := Trunc[int](r)
                if ri >= 0 && ri < DwMaxRegs {
                    st.cur.rule[ri] = RuleValOffset
                    st.cur.val[ri] = Trunc[i64](off) * st.data_align
                }
            }
            0x15 {
                r := c.ULEB() else { return false }
                off := c.SLEB() else { return false }
                ri := Trunc[int](r)
                if ri >= 0 && ri < DwMaxRegs {
                    st.cur.rule[ri] = RuleValOffset
                    st.cur.val[ri] = off * st.data_align
                }
            }
            0x16 {
                _ = c.ULEB() else { return false }
                elen := c.ULEB() else { return false }
                if c.pos + Trunc[uint](elen) > end {
                    return false
                }
                c.pos += Trunc[uint](elen)
            }
            0x2E {
                _ = c.ULEB() else { return false }
            }
            _ {
                return false
            }
        }
    }
    return true
}

FindFdeInSlice(start: uint, end: uint, pc: uint, st: mut CfaState): bool {
    var p := start
    for p + 4 <= end {
        var c := EhCur(pos: p, lim: end)
        len := c.U32() else { break }
        if len == 0 || len == 0xFFFF_FFFF {
            break
        }
        nxt := p + 4 + Trunc[uint](len)
        if nxt > end {
            break
        }
        c.lim = nxt
        cie_id := c.U32() else { break }
        if cie_id != 0 {
            cie_ptr := (p + 4) -% Trunc[uint](cie_id)
            if cie_ptr < p + 4 && ParseCie(cie_ptr, start, end, st) {
                pc_begin := c.Encoded(st.fde_enc, true) else {
                    p = nxt
                    continue
                }
                pc_range := c.Encoded(st.fde_enc & 0x0F, false) else {
                    p = nxt
                    continue
                }
                if u64(pc) >= pc_begin && u64(pc) < pc_begin +% pc_range {
                    if st.has_z {
                        zl := c.ULEB() else {
                            p = nxt
                            continue
                        }
                        if c.pos + Trunc[uint](zl) > nxt {
                            p = nxt
                            continue
                        }
                        c.pos += Trunc[uint](zl)
                    }
                    st.cur = ZeroFrame()
                    st.cie = ZeroFrame()
                    st.sp_top = 0
                    if ExecCfaInsns(st.cie_insns_start, st.cie_insns_end, Trunc[uint](pc_begin), pc, true, st) {
                        st.cie = st.cur
                        if ExecCfaInsns(c.pos, nxt, Trunc[uint](pc_begin), pc, false, st) {
                            return true
                        }
                    }
                }
            }
        }
        p = nxt
    }
    return false
}

// FindFdeInTables looks pc up in every registered table under a hazard slot
// it holds for the whole scan.
FindFdeInTables(pc: uint, st: mut CfaState): bool {
    h := EhPinClaim()
    defer EhPinEnd(h)
    return FindFdeInTablesPinned(pc, st, EhPin(h))
}

// FindFdeInTablesPinned is FindFdeInTables' scan: pin holds the record whose
// table it parses. A record validated live after its pin was stored keeps
// its start and end, and its table stays mapped, until the pin moves on.
FindFdeInTablesPinned(pc: uint, st: mut CfaState, pin: &raw.Atomic[uint]): bool {
    var cur := EhTablesHead()
    for cur != 0 {
        for k in 0..EhSlots {
            // Edge: seq_cst; pairs with EhRegister's Store of the live state.
            s := EhWord(cur, 3, k).Load()
            if s & 3 == 2 {
                // Edge: seq_cst; the pin precedes the validating load in S,
                // which EhWaitUnpinned's load after a writer's Cas relies on.
                pin.Store(EhRecordId(cur, k))
                // Edge: seq_cst; validates the record is still live once pinned.
                if EhWord(cur, 3, k).Load() == s {
                    start := Trunc[uint](EhWord(cur, 1, k).Load())
                    end := Trunc[uint](EhWord(cur, 2, k).Load())
                    if end > start && FindFdeInSlice(start, end, pc, st) {
                        return true
                    }
                }
            }
        }
        // Edge: seq_cst; wait-free traversal of chunk list published under EhTables.mu.
        cur = EhChunkNext(cur).Load()
    }
    return false
}

HasFdeAt(pc: uint): bool {
    var st := CfaState(
        cur: ZeroFrame(), cie: ZeroFrame(),
        stack: [ZeroFrame(); 4], sp_top: 0,
        code_align: 1, data_align: -8, ra_reg: 16, fde_enc: 0, has_z: false,
        cie_insns_start: 0, cie_insns_end: 0,
    )
    return FindFdeInTables(pc, mut st)
}

StepCfa(st: &CfaState, is_arm64: bool, stack_lo: uint, stack_hi: uint, regs: mut []u64): (ok: bool, next_pc: uint) {
    if st.cur.cfa_reg < 0 || st.cur.cfa_reg >= DwMaxRegs {
        return (ok: false, next_pc: 0)
    }
    cfa := regs[st.cur.cfa_reg] +% Trunc[u64](st.cur.cfa_off)
    if st.cur.rule[st.ra_reg] == RuleUndefined {
        return (ok: false, next_pc: 0)
    }
    var nxt: [33]u64 = [0; 33]
    for r in 0..DwMaxRegs {
        rule := st.cur.rule[r]
        if rule == RuleSame {
            nxt[r] = regs[r]
        } else if rule == RuleOffset {
            addr := Trunc[uint](cfa +% Trunc[u64](st.cur.val[r]))
            if stack_hi <= stack_lo + 8 || addr < stack_lo || addr > stack_hi - 8 {
                return (ok: false, next_pc: 0)
            }
            unsafe "addr lies within the validated thread/task stack range" {
                nxt[r] = raw.ReadUnaligned(raw.FromAddr[u64](addr))
            }
        } else if rule == RuleValOffset {
            nxt[r] = cfa +% Trunc[u64](st.cur.val[r])
        } else if rule == RuleRegister {
            sr := Trunc[int](st.cur.val[r])
            if sr < 0 || sr >= DwMaxRegs {
                return (ok: false, next_pc: 0)
            }
            nxt[r] = regs[sr]
        } else {
            nxt[r] = 0
        }
    }
    sp_idx := if is_arm64 { 31 } else { 7 }
    if st.cur.rule[sp_idx] == RuleSame {
        nxt[sp_idx] = cfa
    }
    ra := Trunc[uint](nxt[st.ra_reg])
    if ra == 0 {
        return (ok: false, next_pc: 0)
    }
    for r in 0..DwMaxRegs {
        regs[r] = nxt[r]
    }
    return (ok: true, next_pc: ra)
}

/// EhStepTest runs one `.eh_frame` unwind step against an explicit `.eh_frame`
/// slice `[start, end)` and register array for unit testing across targets.
export EhStepTest(start: uint, end: uint, is_arm64: bool, stack_lo: uint, stack_hi: uint, regs: mut []u64, pc: mut uint): bool {
    var st := CfaState(
        cur: ZeroFrame(), cie: ZeroFrame(),
        stack: [ZeroFrame(); 4], sp_top: 0,
        code_align: 1, data_align: -8, ra_reg: if is_arm64 { 30 } else { 16 }, fde_enc: 0, has_z: false,
        cie_insns_start: 0, cie_insns_end: 0,
    )
    if !FindFdeInSlice(start, end, *pc, mut st) {
        return false
    }
    res := StepCfa(&st, is_arm64, stack_lo, stack_hi, regs)
    if !res.ok {
        return false
    }
    *pc = res.next_pc
    return true
}

// DWARF x86_64 register indices inside Linux ucontext_t gregs (offset 40) and
// macOS x86_64 thread state (offset 16).
const LinDwX64: [17]int = [13, 12, 14, 11, 9, 8, 10, 15, 0, 1, 2, 3, 4, 5, 6, 7, 16]
const MacDwX64: [17]int = [0, 3, 2, 1, 5, 4, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]

LoadFaultRegs(ctx_addr: uint, regs: mut []u64): uint {
    unsafe "ctx_addr is Linux ucontext_t or macOS thread state saved by SigFault" {
        ctx := raw.FromAddr[u8](ctx_addr)
        if Target.arch == Arch.Arm64 {
            base := if Target.os == Os.Macos { 16 } else { 184 }
            for i in 0..31 {
                regs[i] = raw.Read(raw.PtrCast[u8, u64](raw.Offset(ctx, base + i * 8)))
            }
            sp_off := if Target.os == Os.Macos { 264 } else { 432 }
            pc_off := if Target.os == Os.Macos { 272 } else { 440 }
            regs[31] = raw.Read(raw.PtrCast[u8, u64](raw.Offset(ctx, sp_off)))
            return raw.Read(raw.PtrCast[u8, uint](raw.Offset(ctx, pc_off)))
        }
        base := if Target.os == Os.Macos { 16 } else { 40 }
        for d in 0..17 {
            idx := if Target.os == Os.Macos { MacDwX64[d] } else { LinDwX64[d] }
            regs[d] = raw.Read(raw.PtrCast[u8, u64](raw.Offset(ctx, base + idx * 8)))
        }
        return Trunc[uint](regs[16])
    }
}

JitBacktraceWalk(pcs: mut []uint): int {
    is_arm64 := Target.arch == Arch.Arm64
    sp_idx := if is_arm64 { 31 } else { 7 }
    fp_idx := if is_arm64 { 29 } else { 6 }
    var regs: [33]u64 = [0; 33]
    ctx := sys.FaultContextOf(sys.ThreadId())
    if ctx != 0 {
        var pc := LoadFaultRegs(ctx, mut regs)
        if !sys.InCodeRegion(pc) && !HasFdeAt(pc) {
            return -1
        }
        bounds := StackRangeAt(Trunc[uint](regs[sp_idx]))
        lo := bounds.lo
        hi := bounds.hi
        var n := 0
        var first := true
        var st := CfaState(
            cur: ZeroFrame(), cie: ZeroFrame(),
            stack: [ZeroFrame(); 4], sp_top: 0,
            code_align: 1, data_align: -8, ra_reg: if is_arm64 { 30 } else { 16 }, fde_enc: 0, has_z: false,
            cie_insns_start: 0, cie_insns_end: 0,
        )
        for n < pcs.Len() {
            pcs[n] = pc
            n += 1
            lookup := if first { pc } else { pc -% 1 }
            first = false
            if FindFdeInTables(lookup, mut st) {
                step := StepCfa(&st, is_arm64, lo, hi, mut regs)
                if !step.ok {
                    break
                }
                pc = step.next_pc
                continue
            }
            if !FramePointers() {
                break
            }
            fp := Trunc[uint](regs[fp_idx])
            if fp < lo || fp > hi -% 16 || fp & 7 != 0 {
                break
            }
            unsafe "fp lies inside the validated thread/task stack range" {
                next_fp := raw.Read(raw.FromAddr[uint](fp))
                ra := raw.Read(raw.FromAddr[uint](fp + 8))
                if ra == 0 || next_fp <= fp {
                    break
                }
                regs[fp_idx] = u64(next_fp)
                regs[sp_idx] = u64(fp + 16)
                pc = ra
            }
        }
        return n
    }
    if !FramePointers() {
        return -1
    }
    var fp := FramePointer()
    bounds := StackRangeAt(fp)
    lo := bounds.lo
    hi := bounds.hi
    var n := 0
    var st := CfaState(
        cur: ZeroFrame(), cie: ZeroFrame(),
        stack: [ZeroFrame(); 4], sp_top: 0,
        code_align: 1, data_align: -8, ra_reg: if is_arm64 { 30 } else { 16 }, fde_enc: 0, has_z: false,
        cie_insns_start: 0, cie_insns_end: 0,
    )
    for n < pcs.Len() {
        if fp < lo || fp > hi -% 16 || fp & 7 != 0 {
            break
        }
        var next_fp: uint = 0
        var ra: uint = 0
        unsafe "fp lies inside the validated stack range" {
            next_fp = raw.Read(raw.FromAddr[uint](fp))
            ra = raw.Read(raw.FromAddr[uint](fp + 8))
        }
        if ra == 0 {
            break
        }
        pcs[n] = ra
        n += 1
        if FindFdeInTables(ra -% 1, mut st) {
            regs[fp_idx] = u64(next_fp)
            regs[sp_idx] = u64(fp + 16)
            var pc := ra
            for n < pcs.Len() {
                if !FindFdeInTables(pc -% 1, mut st) {
                    break
                }
                step := StepCfa(&st, is_arm64, lo, hi, mut regs)
                if !step.ok {
                    pc = 0
                    break
                }
                pcs[n] = step.next_pc
                n += 1
                pc = step.next_pc
            }
            if pc == 0 {
                break
            }
            fp = Trunc[uint](regs[fp_idx])
            continue
        }
        if next_fp <= fp {
            break
        }
        fp = next_fp
    }
    return n
}
