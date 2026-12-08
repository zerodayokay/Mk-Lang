// Why: the in-process DWARF .eh_frame parser and CFA unwinder used by
// CodeRegion.RegisterUnwind on ELF and Mach-O targets must decode both x86_64
// and aarch64 tables accurately across CIE augmentations, encodings, and CFA ops.
//
// What: unit tests for EhStepTest, EhRegister, and EhUnregister across simulated
// x86_64 and aarch64 stack frames and DWARF encodings.
//
// How: constructs byte-exact CIE/FDE tables and simulated in-memory stacks and
// asserts caller PC, SP, and frame pointer restoration after unwinding.

import std.raw

// Check unwinding a simulated x86_64 frame described by a zR CIE (pcrel|sdata4
// FDE pointers, DW_CFA_def_cfa rsp+8, DW_CFA_offset rip,-8, advance_loc,
// def_cfa_offset 16, offset rbp,-16, def_cfa_register rbp).
test "RT-EhFrame x86_64 DWARF CFA unwinds before and after prologue" {
    // 256-byte simulated stack slot holding saved caller RIP and RBP.
    var stack: [32]u64 = [0; 32]
    unsafe "stack backing and eh_frame table live for the duration of the test" {
        stack_lo := raw.Addr(raw.Data(&stack))
        stack_hi := stack_lo + 256
        var eh: [64]u8 = [0; 64]
        fde_base := raw.Addr(raw.Data(&eh))
        code_base := fde_base +% 0x10000

        // CIE (length=20 -> bytes [4..24)): id=0, ver=1, "zR\0", code=1, data=-8 (0x78), ra=16,
        // aug_len=1, R=0x1B (pcrel|sdata4), DW_CFA_def_cfa(7,8), DW_CFA_offset(16,1)
        eh[0] = 20
        // [4..8] = 0 (cie_id)
        eh[8] = 1
        eh[9] = b'z'
        eh[10] = b'R'
        eh[11] = 0
        eh[12] = 1
        eh[13] = 0x78
        eh[14] = 16
        eh[15] = 1
        eh[16] = 0x1B
        eh[17] = 0x0C
        eh[18] = 7
        eh[19] = 8
        eh[20] = 0x90 // DW_CFA_offset + 16
        eh[21] = 1
        eh[22] = 0
        eh[23] = 0

        // FDE at offset 24 (length=24 -> bytes [28..52)):
        // cie_ptr = (24+4) - 0 = 28; pc_begin field at offset 32 (rel = code_base - field_addr);
        // pc_range = 0x30; aug_len = 0; advance_loc 1, def_cfa_offset 16, offset rbp(6),2,
        // advance_loc 3, def_cfa_register rbp(6).
        eh[24] = 24
        eh[28] = 28 // cie_pointer backward offset from offset 28 to 0
        rel_begin := Trunc[i32](Trunc[i64](code_base) - Trunc[i64](fde_base + 32))
        raw.WriteUnaligned(raw.FromAddr[i32](fde_base + 32), rel_begin)
        raw.WriteUnaligned(raw.FromAddr[u32](fde_base + 36), 0x30)
        eh[40] = 0    // fde aug_len = 0
        eh[41] = 0x41 // advance_loc 1 (offset 1)
        eh[42] = 0x0E // def_cfa_offset 16
        eh[43] = 16
        eh[44] = 0x86 // offset r6 (rbp), 2 (* -8 = -16)
        eh[45] = 2
        eh[46] = 0x43 // advance_loc 3 (offset 4)
        eh[47] = 0x0D // def_cfa_register r6 (rbp)
        eh[48] = 6

        // Trailing zero length terminator at offset 52.
        var regs: [33]u64 = [0; 33]
        // Simulated frame at pc = code_base + 0x10 (past full prologue):
        // caller rsp = stack_lo + 128, [caller_rsp - 8] = ra, [caller_rsp - 16] = caller_rbp
        caller_sp := stack_lo + 128
        raw.WriteUnaligned(raw.FromAddr[u64](caller_sp - 8), 0x2000_0042)
        raw.WriteUnaligned(raw.FromAddr[u64](caller_sp - 16), 0xAABB_CCDD)
        regs[6] = u64(caller_sp - 16) // rbp
        regs[7] = u64(caller_sp - 64) // current rsp
        var pc := code_base + 0x10
        Assert(EhStepTest(fde_base, fde_base + 56, false, stack_lo, stack_hi, mut regs, mut pc))
        Assert(pc == 0x2000_0042)
        Assert(regs[7] == u64(caller_sp))
        Assert(regs[6] == 0xAABB_CCDD)

        // Entry-point fault at pc = code_base (before prologue): CFA = rsp + 8.
        var regs0: [33]u64 = [0; 33]
        raw.WriteUnaligned(raw.FromAddr[u64](caller_sp - 8), 0x3000_0099)
        regs0[7] = u64(caller_sp - 8)
        regs0[6] = 0x1122_3344
        var pc0 := code_base
        Assert(EhStepTest(fde_base, fde_base + 56, false, stack_lo, stack_hi, mut regs0, mut pc0))
        Assert(pc0 == 0x3000_0099)
        Assert(regs0[7] == u64(caller_sp))
        Assert(regs0[6] == 0x1122_3344)
    }
}

test "RT-EhFrame aarch64 DWARF CFA unwinds frame with remembered state" {
    var stack: [32]u64 = [0; 32]
    unsafe "stack backing and aarch64 eh_frame table live for the duration of the test" {
        stack_lo := raw.Addr(raw.Data(&stack))
        stack_hi := stack_lo + 256
        var eh: [80]u8 = [0; 80]
        code_base: uint = 0x4000_0000

        // CIE (length=16 -> [4..20)): ver=1, "\0", code=4, data=-8 (0x78), ra=30,
        // DW_CFA_def_cfa(31, 0)
        eh[0] = 16
        eh[8] = 1
        eh[9] = 0     // "" aug
        eh[10] = 4    // code_align = 4
        eh[11] = 0x78 // data_align = -8
        eh[12] = 30   // ra = x30
        eh[13] = 0x0C // def_cfa sp(31), 0
        eh[14] = 31
        eh[15] = 0
        eh[16] = 0
        eh[17] = 0
        eh[18] = 0
        eh[19] = 0

        // FDE at 20 (length=36 -> [24..60)): cie_ptr = 24, absptr pc_begin(8B),
        // absptr pc_range(8B) = 0x40, advance_loc 3 (*4 = +12B),
        // def_cfa(29, 32), offset x30(30), 3 (* -8 = -24), offset x29(29), 4 (* -8 = -32),
        // remember_state, advance_loc 2 (+8B), def_cfa(31, 0), restore_state (before target!).
        eh_base := raw.Addr(raw.Data(&eh))
        eh[20] = 36
        eh[24] = 24
        raw.WriteUnaligned(raw.FromAddr[u64](eh_base + 28), u64(code_base))
        raw.WriteUnaligned(raw.FromAddr[u64](eh_base + 36), 0x40)
        eh[44] = 0x43 // advance_loc 3 -> +12 bytes
        eh[45] = 0x0C // def_cfa x29, 32
        eh[46] = 29
        eh[47] = 32
        eh[48] = 0x9E // offset x30, 3 (-24)
        eh[49] = 3
        eh[50] = 0x9D // offset x29, 4 (-32)
        eh[51] = 4
        eh[52] = 0x0A // remember_state
        eh[53] = 0x42 // advance_loc 2 -> +20 bytes
        eh[54] = 0x0C // def_cfa sp(31), 0
        eh[55] = 31
        eh[56] = 0
        eh[57] = 0x0B // restore_state
        eh[58] = 0x42 // advance_loc 2 -> +28 bytes (restored frame state!)

        caller_sp := stack_lo + 160
        // cfa = x29 + 32 = caller_sp; saved x30 at cfa - 24, saved x29 at cfa - 32
        raw.WriteUnaligned(raw.FromAddr[u64](caller_sp - 24), 0x5000_0088)
        raw.WriteUnaligned(raw.FromAddr[u64](caller_sp - 32), 0xCAFE_BABE)
        var regs: [33]u64 = [0; 33]
        regs[29] = u64(caller_sp - 32)
        regs[31] = u64(caller_sp - 64)
        var pc := code_base + 16 // inside saved body: cfa = x29 + 32
        Assert(EhStepTest(eh_base, eh_base + 64, true, stack_lo, stack_hi, mut regs, mut pc))
        Assert(pc == 0x5000_0088)
        Assert(regs[31] == u64(caller_sp))
        Assert(regs[29] == 0xCAFE_BABE)

        // At pc = code_base + 32 (after restore_state): should restore x29+32 again.
        var regs2: [33]u64 = [0; 33]
        regs2[29] = u64(caller_sp - 32)
        regs2[31] = u64(caller_sp - 64)
        var pc2 := code_base + 32
        Assert(EhStepTest(eh_base, eh_base + 64, true, stack_lo, stack_hi, mut regs2, mut pc2))
        Assert(pc2 == 0x5000_0088)
        Assert(regs2[29] == 0xCAFE_BABE)

        // Check truncated buffer cleanly returns false without crashing.
        var pc_bad := code_base + 16
        Assert(!EhStepTest(eh_base, eh_base + 12, true, stack_lo, stack_hi, mut regs2, mut pc_bad))
    }
}
