// Why: SPIR-V is the single shader interface for both D3D12 and Vulkan, and
// shader blobs may arrive from untrusted files or callers.
//
// What: bounded O(words) SPIR-V parser and validator (CheckSpirv and
// ReflectSpirv), checking header, logical layout, ID bounds, NUL-terminated
// strings, iterative type layout (depth <= 64, sizes < 4 GiB, each type
// sized once per module, array lengths read in full from integer
// constants), duplicate bindings, counter buffers, combined samplers,
// push-constant row straddling, and dynamic array non-constant indexing.
// Past 1,024 recorded decorations or 256 integer constants it fails
// LimitExceeded rather than dropping facts. Decorations are kept sorted, so
// each lookup is a binary search.
//
// How: two-pass zero-panic walker over little-endian SPIR-V words; CheckShader
// runs with fixed stack tables (allocates nothing), while NewShader allocates
// reflection data onto the device heap.

import std.mem

SpvHashU32(x: u32, mask: int): int {
    h := x ^ (x >> 16)
    return int(h) & mask
}

SpvScratchInit(s: mut SpvScratch) {
    s.type_count = 0
    for i in 0..1024 {
        s.type_hash[i] = -1
    }
    s.var_count = 0
    s.dec_count = 0
    s.const_count = 0
    for i in 0..512 {
        s.const_hash[i] = -1
    }
}

SpvAddType(s: mut SpvScratch, rec: SpvTypeRec): Invalid!void {
    if s.type_count >= 512 {
        fail Invalid(misuse: Misuse.LimitExceeded, at: rec.word_pos)
    }
    idx := s.type_count
    s.types[idx] = rec
    s.type_count += 1
    var h := SpvHashU32(rec.id, 1023)
    for _ in 0..1024 {
        if s.type_hash[h] < 0 {
            s.type_hash[h] = Cast[i16](idx)
            return
        }
        h = (h + 1) & 1023
    }
}

SpvFindType(s: &SpvScratch, id: u32): int {
    var h := SpvHashU32(id, 1023)
    for _ in 0..1024 {
        slot := int(s.type_hash[h])
        if slot < 0 {
            return -1
        }
        if s.types[slot].id == id {
            return slot
        }
        h = (h + 1) & 1023
    }
    return -1
}

SpvAddConst(s: mut SpvScratch, id: u32, val: int, at: int): Invalid!void {
    if s.const_count >= 256 {
        fail Invalid(misuse: Misuse.LimitExceeded, at)
    }
    idx := s.const_count
    s.const_ids[idx] = id
    s.const_vals[idx] = val
    s.const_count += 1
    var h := SpvHashU32(id, 511)
    for _ in 0..512 {
        if s.const_hash[h] < 0 {
            s.const_hash[h] = Cast[i16](idx)
            return
        }
        h = (h + 1) & 511
    }
}

// Records the OpConstant or OpSpecConstant at pos when its type is an integer,
// the only constants the reader looks up (array lengths, access-chain
// indices). Its type must be declared already. The value is kept as a
// length: any negative value as -1, and any value past SpirvMaxTypeSize as
// SpirvMaxTypeSize + 1.
SpvAddIntConst(s: mut SpvScratch, b: []u8, pos: int, wc: int): Invalid!void {
    ti := SpvFindType(&s, ReadWord(b, pos + 1))
    if ti < 0 {
        fail Invalid(misuse: Misuse.BadShader, at: pos)
    }
    if s.types[ti].op != SpvOpTypeInt {
        return
    }
    width := s.types[ti].w1
    if width == 0 || width > 64 || width % 8 != 0 {
        fail Invalid(misuse: Misuse.BadShader, at: pos)
    }
    words := if width > 32 { 2 } else { 1 }
    signed := s.types[ti].w2 != 0
    if wc < 3 + words {
        fail Invalid(misuse: Misuse.BadShader, at: pos)
    }
    lo := ReadWord(b, pos + 3)
    hi := if words == 2 { ReadWord(b, pos + 4) } else { u32(0) }
    top := if words == 2 { hi } else { lo }
    var val := int(lo)
    if signed && top >= 0x80000000 {
        val = -1
    } else if hi != 0 {
        val = SpirvMaxTypeSize + 1
    }
    try SpvAddConst(s, ReadWord(b, pos + 2), val, pos)
}

SpvFindConst(s: &SpvScratch, id: u32): ?int {
    var h := SpvHashU32(id, 511)
    for _ in 0..512 {
        slot := int(s.const_hash[h])
        if slot < 0 {
            return none
        }
        if s.const_ids[slot] == id {
            return some(s.const_vals[slot])
        }
        h = (h + 1) & 511
    }
    return none
}

// Whether the reader ever looks dec up; only those decorations are recorded.
SpvDecRead(dec: u32): bool {
    return dec == SpvDecBlock || dec == SpvDecBufferBlock || dec == SpvDecArrayStride ||
        dec == SpvDecMatrixStride || dec == SpvDecBuiltIn || dec == SpvDecNonWritable ||
        dec == SpvDecLocation || dec == SpvDecBinding || dec == SpvDecDescriptorSet || dec == SpvDecOffset
}

// Orders decorations by (target, member, dec); member is -1 for a decoration
// of the whole target.
SpvDecBefore(d: &SpvDecRec, target: u32, member: i32, dec: u32): bool {
    if d.target != target {
        return d.target < target
    }
    if d.member != member {
        return d.member < member
    }
    return d.dec < dec
}

// Keeps decs sorted by (target, member, dec), a new record after the equal
// ones, so the first decoration of a key is the one found.
SpvAddDec(s: mut SpvScratch, rec: SpvDecRec, at: int): Invalid!void {
    if !SpvDecRead(rec.dec) {
        return
    }
    if s.dec_count >= 1024 {
        fail Invalid(misuse: Misuse.LimitExceeded, at)
    }
    var p := s.dec_count
    for p > 0 && !SpvDecBefore(
        &s.decs[p - 1],
        rec.target,
        rec.member,
        rec.dec,
    ) && !SpvDecSame(&s.decs[p - 1], rec) {
        s.decs[p] = s.decs[p - 1]
        p -= 1
    }
    s.decs[p] = rec
    s.dec_count += 1
}

SpvDecSame(d: &SpvDecRec, rec: SpvDecRec): bool {
    return d.target == rec.target && d.member == rec.member && d.dec == rec.dec
}

// The value of the first decoration (target, member, dec), by binary search.
SpvFindDec(s: &SpvScratch, target: u32, member: i32, dec: u32): ?u32 {
    var lo := 0
    var hi := s.dec_count
    for lo < hi {
        mid := (lo + hi) / 2
        if SpvDecBefore(&s.decs[mid], target, member, dec) {
            lo = mid + 1
        } else {
            hi = mid
        }
    }
    if lo < s.dec_count && SpvDecSame(&s.decs[lo], SpvDecRec(target, member, dec, val: 0)) {
        return some(s.decs[lo].val)
    }
    return none
}

SpvHasDec(s: &SpvScratch, target: u32, dec: u32): bool {
    return SpvFindDec(s, target, -1, dec).IsSome()
}

SpvGetDecVal(s: &SpvScratch, target: u32, dec: u32): ?u32 {
    return SpvFindDec(s, target, -1, dec)
}

SpvGetMemberDecVal(s: &SpvScratch, target: u32, member: int, dec: u32): ?u32 {
    if member < 0 || member > 0x7FFFFFFF {
        return none
    }
    return SpvFindDec(s, target, Trunc[i32](member), dec)
}

SpvHasMemberDec(s: &SpvScratch, target: u32, member: int, dec: u32): bool {
    return SpvGetMemberDecVal(s, target, member, dec).IsSome()
}

// x * y for sizes in 0..=SpirvMaxTypeSize, or LimitExceeded past it.
SpvSizeMul(x: int, y: int, at: int): Invalid!int {
    if y != 0 && x > SpirvMaxTypeSize / y {
        fail Invalid(misuse: Misuse.LimitExceeded, at)
    }
    return x * y
}

// x + y for sizes in 0..=SpirvMaxTypeSize, or LimitExceeded past it.
SpvSizeAdd(x: int, y: int, at: int): Invalid!int {
    if x > SpirvMaxTypeSize - y {
        fail Invalid(misuse: Misuse.LimitExceeded, at)
    }
    return x + y
}

// Iterative type byte size calculation with explicit stack (depth <= 64).
struct SpvSizeFrame {
    type_id: u32
    step: int
    acc_size: int
    member_idx: int
}

// Every size it computes stays within SpirvMaxTypeSize. sizes[ti] holds the
// size of s.types[ti], or -1 before it is known; the caller keeps it for the
// whole module, so each type is walked once however many members, bindings
// or push-constant members share it. An array length must be a positive
// integer OpConstant or OpSpecConstant.
SpvTypeSize(b: []u8, s: &SpvScratch, sizes: mut [512]int, root_id: u32): Invalid!int {
    var stack: [64]SpvSizeFrame = [Zero[SpvSizeFrame](); 64]
    var sp := 0
    stack[0] = SpvSizeFrame(type_id: root_id, step: 0, acc_size: 0, member_idx: 0)
    var last_result := 0
    for sp >= 0 {
        ti := SpvFindType(s, stack[sp].type_id)
        if ti < 0 {
            fail Invalid(misuse: Misuse.BadShader, at: -1)
        }
        t := &s.types[ti]
        if stack[sp].step == 0 && sizes[ti] >= 0 {
            last_result = sizes[ti]
            sp -= 1
            continue
        }
        if t.op == SpvOpTypeBool {
            last_result = 4
        } else if t.op == SpvOpTypeInt || t.op == SpvOpTypeFloat {
            w := int(t.w1)
            if w <= 0 || w > 64 || w % 8 != 0 {
                fail Invalid(misuse: Misuse.BadShader, at: t.word_pos)
            }
            last_result = w / 8
        } else if t.op == SpvOpTypeVector || t.op == SpvOpTypeMatrix || t.op == SpvOpTypeArray || t.op == SpvOpTypeRuntimeArray {
            if stack[sp].step == 0 {
                if sp + 1 >= SpirvMaxTypeDepth {
                    fail Invalid(misuse: Misuse.BadShader, at: t.word_pos)
                }
                stack[sp].step = 1
                sp += 1
                stack[sp] = SpvSizeFrame(type_id: t.w1, step: 0, acc_size: 0, member_idx: 0)
                continue
            }
            if t.op == SpvOpTypeVector {
                cnt := int(t.w2)
                if cnt < 2 || cnt > 4 {
                    fail Invalid(misuse: Misuse.BadShader, at: t.word_pos)
                }
                last_result = try SpvSizeMul(last_result, cnt, t.word_pos)
            } else if t.op == SpvOpTypeMatrix {
                cols := int(t.w2)
                if cols < 2 || cols > 4 {
                    fail Invalid(misuse: Misuse.BadShader, at: t.word_pos)
                }
                // Conservative 16-byte stride per column/row when not overridden by MatrixStride.
                col_sz := if last_result < 16 { 16 } else { last_result }
                last_result = try SpvSizeMul(col_sz, cols, t.word_pos)
            } else if t.op == SpvOpTypeArray {
                arr_len := match SpvFindConst(s, t.w2) {
                    some(n) { n }
                    none { fail Invalid(misuse: Misuse.ShaderMismatch, at: t.word_pos) }
                }
                if arr_len < 1 {
                    fail Invalid(misuse: Misuse.BadShader, at: t.word_pos)
                }
                if arr_len > SpirvMaxTypeSize {
                    fail Invalid(misuse: Misuse.LimitExceeded, at: t.word_pos)
                }
                stride := int(SpvGetDecVal(
                    s,
                    t.id,
                    SpvDecArrayStride,
                ) else { Trunc[u32](last_result) })
                last_result = try SpvSizeMul(stride, arr_len, t.word_pos)
            } else {
                last_result = int(SpvGetDecVal(
                    s,
                    t.id,
                    SpvDecArrayStride,
                ) else { Trunc[u32](last_result) })
            }
        } else if t.op == SpvOpTypeStruct {
            mcount := t.wc - 2
            if stack[sp].step == 0 && mcount > 0 {
                if sp + 1 >= SpirvMaxTypeDepth {
                    fail Invalid(misuse: Misuse.BadShader, at: t.word_pos)
                }
                stack[sp].step = 1
                stack[sp].member_idx = 0
                stack[sp].acc_size = 0
                mid := ReadWord(b, t.word_pos + 2)
                sp += 1
                stack[sp] = SpvSizeFrame(type_id: mid, step: 0, acc_size: 0, member_idx: 0)
                continue
            }
            if mcount > 0 {
                mi := stack[sp].member_idx
                moff := int(SpvGetMemberDecVal(
                    s,
                    t.id,
                    mi,
                    SpvDecOffset,
                ) else { Trunc[u32](stack[sp].acc_size) })
                end_off := try SpvSizeAdd(moff, last_result, t.word_pos)
                if end_off > stack[sp].acc_size {
                    stack[sp].acc_size = end_off
                }
                next_mi := mi + 1
                if next_mi < mcount {
                    if sp + 1 >= SpirvMaxTypeDepth {
                        fail Invalid(misuse: Misuse.BadShader, at: t.word_pos)
                    }
                    stack[sp].member_idx = next_mi
                    mid := ReadWord(b, t.word_pos + 2 + next_mi)
                    sp += 1
                    stack[sp] = SpvSizeFrame(type_id: mid, step: 0, acc_size: 0, member_idx: 0)
                    continue
                }
            }
            last_result = stack[sp].acc_size
        } else {
            last_result = 0
        }
        sizes[ti] = last_result
        sp -= 1
    }
    return last_result
}

// Checks push-constant block rules: no array or struct members, and no member
// straddles a 16-byte row.
SpvCheckPushConstant(b: []u8, s: &SpvScratch, sizes: mut [512]int, struct_id: u32): Invalid!int {
    ti := SpvFindType(s, struct_id)
    if ti < 0 || s.types[ti].op != SpvOpTypeStruct {
        fail Invalid(misuse: Misuse.ShaderMismatch, at: -1)
    }
    t := &s.types[ti]
    mcount := t.wc - 2
    var max_end := 0
    for mi in 0..mcount {
        mid := ReadWord(b, t.word_pos + 2 + mi)
        mti := SpvFindType(s, mid)
        if mti < 0 {
            fail Invalid(misuse: Misuse.BadShader, at: t.word_pos)
        }
        mt := &s.types[mti]
        if mt.op == SpvOpTypeArray || mt.op == SpvOpTypeRuntimeArray || mt.op == SpvOpTypeStruct {
            fail Invalid(misuse: Misuse.ShaderMismatch, at: mt.word_pos)
        }
        off := int(SpvGetMemberDecVal(s, struct_id, mi, SpvDecOffset) else { Trunc[u32](max_end) })
        msz := try SpvTypeSize(b, s, sizes, mid)
        if msz > 0 {
            if mt.op == SpvOpTypeMatrix {
                cols := int(mt.w2)
                mstride := int(SpvGetMemberDecVal(
                    s,
                    struct_id,
                    mi,
                    SpvDecMatrixStride,
                ) else { u32(16) })
                col_sz := try SpvTypeSize(b, s, sizes, mt.w1)
                if mstride <= 0 || col_sz <= 0 || col_sz > 16 {
                    fail Invalid(misuse: Misuse.ShaderMismatch, at: mt.word_pos)
                }
                for c in 0..cols {
                    coff := off + c * mstride
                    if (coff / 16) != ((coff + col_sz - 1) / 16) {
                        fail Invalid(misuse: Misuse.ShaderMismatch, at: mt.word_pos)
                    }
                }
            } else {
                if (off / 16) != ((off + msz - 1) / 16) {
                    fail Invalid(misuse: Misuse.ShaderMismatch, at: mt.word_pos)
                }
            }
        }
        end := try SpvSizeAdd(off, msz, mt.word_pos)
        if end > max_end {
            max_end = end
        }
    }
    return max_end
}

SpvScalarClass(s: &SpvScratch, type_id: u32): u8 {
    var cur := type_id
    for _ in 0..8 {
        ti := SpvFindType(s, cur)
        if ti < 0 {
            return NumClassFloat
        }
        t := &s.types[ti]
        if t.op == SpvOpTypeVector || t.op == SpvOpTypeArray {
            cur = t.w1
            continue
        }
        if t.op == SpvOpTypeInt {
            return if t.w2 != 0 { NumClassSint } else { NumClassUint }
        }
        return NumClassFloat
    }
    return NumClassFloat
}

SpvImageDim(dim: u32, arrayed: u32): ?ViewDimension {
    if dim == 1 {
        return if arrayed != 0 { some(ViewDimension.D2Array) } else { some(ViewDimension.D2) }
    }
    if dim == 3 {
        return if arrayed != 0 { some(ViewDimension.CubeArray) } else { some(ViewDimension.Cube) }
    }
    return none
}

// Logical layout section index (1..5), or 0 for error.
SpvSectionOf(op: u16): int {
    return match op {
        17 | 10 | 11 | 14 | 15 | 16 | 331 { 1 }
        7 | 2 | 3 | 4 | 5 | 6 | 330 { 2 }
        71 | 72 | 73 | 74 | 75 | 332 | 5632 | 5633 { 3 }
        19 | 20 | 21 | 22 | 23 | 24 | 25 | 26 | 27 | 28 | 29 | 30 | 32 |
            41 | 42 | 43 | 44 | 46 | 48 | 49 | 50 | 51 | 52 | 59 { 4 }
        _ { 5 }
    }
}

ValidateAndParseSpirv(
    b: []u8,
    stage: Stage,
    entry: str,
    a: ?&Alloc,
): Error!?SpirvReflection from a {
    if b.Len() < 20 || b.Len() % 4 != 0 {
        fail Invalid(misuse: Misuse.BadShader, at: -1)
    }
    magic := ReadWord(b, 0)
    if magic != SpirvMagic {
        fail Invalid(misuse: Misuse.BadShader, at: 0)
    }
    ver := ReadWord(b, 1)
    major := (ver >> 16) & 0xFF
    minor := (ver >> 8) & 0xFF
    if major != 1 || minor > 6 || (ver & 0xFF0000FF) != 0 {
        fail Invalid(misuse: Misuse.BadShader, at: 1)
    }
    bound := ReadWord(b, 3)
    if bound == 0 || bound > SpirvMaxBound {
        fail Invalid(misuse: Misuse.BadShader, at: 3)
    }
    if ReadWord(b, 4) != 0 {
        fail Invalid(misuse: Misuse.BadShader, at: 4)
    }

    var scr: SpvScratch = Zero[SpvScratch]()
    SpvScratchInit(mut scr)

    total_words := b.Len() / 4
    want_model := SpvStageToExecModel(stage)
    var seen_any_entry := false
    var seen_stage_entry := false
    var seen_matching_entry := false
    var target_entry_id: u32 = 0
    var uses_draw_params := false
    var local_x := 1
    var local_y := 1
    var local_z := 1
    var seen_function := false
    var max_section := 1

    var pos := 5
    for pos < total_words {
        opword := ReadWord(b, pos)
        wc := int(opword >> 16)
        op := Trunc[u16](opword & 0xFFFF)
        if wc == 0 || pos + wc > total_words {
            fail Invalid(misuse: Misuse.BadShader, at: pos)
        }

        // Logical layout ordering: preamble sections 1..4 must precede OpFunction (section 5).
        if op == SpvOpFunction {
            seen_function = true
        }
        sec := SpvSectionOf(op)
        is_fn_var := op == SpvOpVariable && wc >= 4 && ReadWord(b, pos + 3) == 7
        if seen_function && sec < 5 && !is_fn_var {
            fail Invalid(misuse: Misuse.BadShader, at: pos)
        }
        if !seen_function {
            if sec == 1 && max_section > 1 {
                // OpExecutionMode(16) and OpEntryPoint(15) live in section 1.
                fail Invalid(misuse: Misuse.BadShader, at: pos)
            }
            if sec == 3 && max_section > 3 {
                fail Invalid(misuse: Misuse.BadShader, at: pos)
            }
            if sec > max_section {
                max_section = sec
            }
        }

        // Check minimum word count and result ID bounds for known preamble ops.
        if SpvHasResultId(op) {
            id_w := SpvResultIdWord(op)
            if wc <= id_w {
                fail Invalid(misuse: Misuse.BadShader, at: pos)
            }
            rid := ReadWord(b, pos + id_w)
            if rid == 0 || rid >= bound {
                fail Invalid(misuse: Misuse.BadShader, at: pos)
            }
        }

        if op == SpvOpCapability {
            if wc < 2 {
                fail Invalid(misuse: Misuse.BadShader, at: pos)
            }
            if ReadWord(b, pos + 1) == SpvCapDrawParameters {
                uses_draw_params = true
            }
        } else if op == SpvOpExtension || op == SpvOpSourceExtension || op == SpvOpModuleProcessed {
            if wc < 2 || SpvReadStringEnd(b, pos + 1, pos + wc) < 0 {
                fail Invalid(misuse: Misuse.BadShader, at: pos)
            }
        } else if op == SpvOpExtInstImport || op == SpvOpString || op == SpvOpName {
            if wc < 3 || SpvReadStringEnd(b, pos + 2, pos + wc) < 0 {
                fail Invalid(misuse: Misuse.BadShader, at: pos)
            }
            id0 := ReadWord(b, pos + 1)
            if id0 == 0 || id0 >= bound {
                fail Invalid(misuse: Misuse.BadShader, at: pos)
            }
        } else if op == SpvOpMemberName {
            if wc < 4 || SpvReadStringEnd(b, pos + 3, pos + wc) < 0 {
                fail Invalid(misuse: Misuse.BadShader, at: pos)
            }
        } else if op == SpvOpEntryPoint {
            if wc < 4 {
                fail Invalid(misuse: Misuse.BadShader, at: pos)
            }
            model := ReadWord(b, pos + 1)
            eid := ReadWord(b, pos + 2)
            if eid == 0 || eid >= bound {
                fail Invalid(misuse: Misuse.BadShader, at: pos)
            }
            name_end := SpvReadStringEnd(b, pos + 3, pos + wc)
            if name_end < 0 {
                fail Invalid(misuse: Misuse.BadShader, at: pos)
            }
            // Remaining words are interface variable IDs.
            for wi in name_end..(pos + wc) {
                if ReadWord(b, wi) >= bound {
                    fail Invalid(misuse: Misuse.BadShader, at: pos)
                }
            }
            seen_any_entry = true
            if model == want_model {
                seen_stage_entry = true
                if SpvStringEq(b, pos + 3, name_end, entry) {
                    seen_matching_entry = true
                    target_entry_id = eid
                }
            }
        } else if op == SpvOpExecutionMode {
            if wc < 3 {
                fail Invalid(misuse: Misuse.BadShader, at: pos)
            }
            eid := ReadWord(b, pos + 1)
            if eid >= bound {
                fail Invalid(misuse: Misuse.BadShader, at: pos)
            }
            mode := ReadWord(b, pos + 2)
            if mode == SpvModeLocalSize {
                if wc < 6 {
                    fail Invalid(misuse: Misuse.BadShader, at: pos)
                }
                if !seen_matching_entry || eid == target_entry_id {
                    local_x = int(ReadWord(b, pos + 3))
                    local_y = int(ReadWord(b, pos + 4))
                    local_z = int(ReadWord(b, pos + 5))
                }
            }
        } else if op == SpvOpDecorate {
            if wc < 3 {
                fail Invalid(misuse: Misuse.BadShader, at: pos)
            }
            tgt := ReadWord(b, pos + 1)
            if tgt >= bound {
                fail Invalid(misuse: Misuse.BadShader, at: pos)
            }
            dec := ReadWord(b, pos + 2)
            if dec == SpvDecCounterBuffer {
                fail Invalid(misuse: Misuse.ShaderMismatch, at: pos)
            }
            val := if wc >= 4 { ReadWord(b, pos + 3) } else { u32(0) }
            try SpvAddDec(mut scr, SpvDecRec(target: tgt, member: -1, dec, val), pos)
        } else if op == SpvOpMemberDecorate {
            if wc < 4 {
                fail Invalid(misuse: Misuse.BadShader, at: pos)
            }
            tgt := ReadWord(b, pos + 1)
            if tgt >= bound {
                fail Invalid(misuse: Misuse.BadShader, at: pos)
            }
            mem_w := ReadWord(b, pos + 2)
            if mem_w > 0x7FFFFFFF {
                fail Invalid(misuse: Misuse.BadShader, at: pos)
            }
            mem := Trunc[i32](mem_w)
            dec := ReadWord(b, pos + 3)
            if dec == SpvDecCounterBuffer {
                fail Invalid(misuse: Misuse.ShaderMismatch, at: pos)
            }
            val := if wc >= 5 { ReadWord(b, pos + 4) } else { u32(0) }
            try SpvAddDec(mut scr, SpvDecRec(target: tgt, member: mem, dec, val), pos)
        } else if SpvTypeIdWord(op) {
            if wc < 2 {
                fail Invalid(misuse: Misuse.BadShader, at: pos)
            }
            rid := ReadWord(b, pos + 1)
            w1 := if wc >= 3 { ReadWord(b, pos + 2) } else { u32(0) }
            w2 := if wc >= 4 { ReadWord(b, pos + 3) } else { u32(0) }
            w3 := if wc >= 5 { ReadWord(b, pos + 4) } else { u32(0) }
            w4 := if wc >= 6 { ReadWord(b, pos + 5) } else { u32(0) }
            w5 := if wc >= 7 { ReadWord(b, pos + 6) } else { u32(0) }
            w6 := if wc >= 8 { ReadWord(b, pos + 7) } else { u32(0) }
            // Check type operand ID bounds for pointer, vector, matrix, image, array, struct.
            if op == SpvOpTypeVector || op == SpvOpTypeMatrix || op == SpvOpTypeRuntimeArray {
                if w1 >= bound { fail Invalid(misuse: Misuse.BadShader, at: pos) }
            } else if op == SpvOpTypePointer {
                if w2 >= bound { fail Invalid(misuse: Misuse.BadShader, at: pos) }
            } else if op == SpvOpTypeImage {
                if w1 >= bound { fail Invalid(misuse: Misuse.BadShader, at: pos) }
            } else if op == SpvOpTypeArray {
                if w1 >= bound || w2 >= bound { fail Invalid(misuse: Misuse.BadShader, at: pos) }
            } else if op == SpvOpTypeStruct {
                for wi in 2..wc {
                    if ReadWord(
                        b,
                        pos + wi,
                    ) >= bound { fail Invalid(misuse: Misuse.BadShader, at: pos) }
                }
            }
            try SpvAddType(
                mut scr,
                SpvTypeRec(id: rid, op, w1, w2, w3, w4, w5, w6, word_pos: pos, wc),
            )
        } else if op == SpvOpConstant {
            if wc < 4 { fail Invalid(misuse: Misuse.BadShader, at: pos) }
            if ReadWord(b, pos + 1) >= bound { fail Invalid(misuse: Misuse.BadShader, at: pos) }
            try SpvAddIntConst(mut scr, b, pos, wc)
        } else if op == SpvOpConstantTrue || op == SpvOpConstantFalse || op == SpvOpConstantNull || op == SpvOpSpecConstant || op == SpvOpSpecConstantTrue || op == SpvOpSpecConstantFalse {
            if wc < 3 { fail Invalid(misuse: Misuse.BadShader, at: pos) }
            if ReadWord(b, pos + 1) >= bound { fail Invalid(misuse: Misuse.BadShader, at: pos) }
            if op == SpvOpSpecConstant {
                try SpvAddIntConst(mut scr, b, pos, wc)
            }
        } else if op == SpvOpVariable {
            if wc < 4 { fail Invalid(misuse: Misuse.BadShader, at: pos) }
            pty := ReadWord(b, pos + 1)
            vid := ReadWord(b, pos + 2)
            sc := ReadWord(b, pos + 3)
            if pty >= bound { fail Invalid(misuse: Misuse.BadShader, at: pos) }
            if wc >= 5 && ReadWord(
                b,
                pos + 4,
            ) >= bound { fail Invalid(misuse: Misuse.BadShader, at: pos) }
            if !seen_function {
                if scr.var_count >= 64 {
                    fail Invalid(misuse: Misuse.LimitExceeded, at: pos)
                }
                set_v := SpvGetDecVal(&scr, vid, SpvDecDescriptorSet)
                bind_v := SpvGetDecVal(&scr, vid, SpvDecBinding)
                loc_v := SpvGetDecVal(&scr, vid, SpvDecLocation)
                loc_i := match loc_v {
                    some(l) { Trunc[i32](l) }
                    none { -1 }
                }
                scr.vars[scr.var_count] = SpvVarRec(
                    id: vid,
                    ptr_type: pty,
                    sc,
                    set: set_v else { u32(0) },
                    binding: bind_v else { u32(0) },
                    has_set: set_v.IsSome(),
                    has_binding: bind_v.IsSome(),
                    location: loc_i,
                    has_builtin: SpvHasDec(&scr, vid, SpvDecBuiltIn),
                    non_writable: SpvHasDec(&scr, vid, SpvDecNonWritable),
                    non_const_index: false,
                )
                scr.var_count += 1
            }
        } else if op == SpvOpAccessChain || op == SpvOpInBoundsAccessChain || op == SpvOpPtrAccessChain {
            if wc < 4 { fail Invalid(misuse: Misuse.BadShader, at: pos) }
            rty := ReadWord(b, pos + 1)
            base_id := ReadWord(b, pos + 3)
            if rty >= bound || base_id >= bound { fail Invalid(misuse: Misuse.BadShader, at: pos) }
            first_idx_w := if op == SpvOpPtrAccessChain { 5 } else { 4 }
            if wc > first_idx_w {
                idx_id := ReadWord(b, pos + first_idx_w)
                if idx_id >= bound { fail Invalid(misuse: Misuse.BadShader, at: pos) }
                if SpvFindConst(&scr, idx_id).IsNone() {
                    for vi in 0..scr.var_count {
                        if scr.vars[vi].id == base_id {
                            scr.vars[vi].non_const_index = true
                        }
                    }
                }
            }
        }

        pos += wc
    }

    if !seen_any_entry {
        fail Invalid(misuse: Misuse.BadShader, at: -1)
    }
    if !seen_stage_entry {
        fail Invalid(misuse: Misuse.StageMismatch, at: -1)
    }
    if !seen_matching_entry {
        fail Invalid(misuse: Misuse.ShaderMismatch, at: -1)
    }

    // Resolve global variables, check duplicate (set, binding), push constants, and inputs.
    var seen_push := false
    var push_size := 0

    // When a is some, populate reflection lists; otherwise validate in place with stack checks.
    var has_refl := false
    init_alloc := match a {
        some(al) { al }
        none { NullAllocFallback() }
    }
    var out_bindings := HeapList[SpvBinding].New(init_alloc)
    onerr out_bindings.Free(init_alloc)
    var out_inputs := HeapList[SpvVertexInput].New(init_alloc)
    onerr out_inputs.Free(init_alloc)
    match a {
        some(_) { has_refl = true }
        none {}
    }

    var seen_sets: [64]u32 = [0; 64]
    var seen_binds: [64]u32 = [0; 64]
    var seen_sb_count := 0
    // Type sizes, shared by every block and the push-constant block.
    var sizes: [512]int = [-1; 512]

    for vi in 0..scr.var_count {
        v := &scr.vars[vi]
        pti := SpvFindType(&scr, v.ptr_type)
        if pti < 0 || scr.types[pti].op != SpvOpTypePointer {
            fail Invalid(misuse: Misuse.BadShader, at: -1)
        }
        pointee := scr.types[pti].w2
        var elem_ty := pointee
        var is_arr := false
        eti := SpvFindType(&scr, pointee)
        if eti >= 0 && (scr.types[eti].op == SpvOpTypeArray || scr.types[eti].op == SpvOpTypeRuntimeArray) {
            elem_ty = scr.types[eti].w1
            is_arr = true
        }

        if v.sc == SpvScPushConstant {
            if seen_push {
                fail Invalid(misuse: Misuse.ShaderMismatch, at: -1)
            }
            seen_push = true
            push_size = try SpvCheckPushConstant(b, &scr, mut sizes, elem_ty)
            continue
        }

        if v.sc == SpvScInput && stage == Stage.Vertex && !v.has_builtin && v.location >= 0 {
            cls := SpvScalarClass(&scr, pointee)
            if has_refl {
                try out_inputs.Push(
                    a.Must(),
                    SpvVertexInput(location: int(v.location), num_class: cls),
                )
            }
            continue
        }

        if v.sc == SpvScUniform || v.sc == SpvScStorageBuffer || v.sc == SpvScUniformConstant {
            if !v.has_set || !v.has_binding {
                continue
            }
            // Duplicate (set, binding) check: DXC ignores register class when assigning SPIR-V bindings.
            for k in 0..seen_sb_count {
                if seen_sets[k] == v.set && seen_binds[k] == v.binding {
                    fail Invalid(misuse: Misuse.ShaderMismatch, at: int(v.binding))
                }
            }
            if seen_sb_count < 64 {
                seen_sets[seen_sb_count] = v.set
                seen_binds[seen_sb_count] = v.binding
                seen_sb_count += 1
            }

            el_idx := SpvFindType(&scr, elem_ty)
            if el_idx < 0 {
                fail Invalid(misuse: Misuse.BadShader, at: -1)
            }
            el := &scr.types[el_idx]

            if v.sc == SpvScUniformConstant {
                if el.op == SpvOpTypeSampler {
                    if has_refl {
                        try out_bindings.Push(
                            a.Must(),
                            SpvBinding(
                                set: v.set,
                                binding: v.binding,
                                kind: SpvBindSampler,
                                read_only: true,
                                block_size: 0,
                                dim: ViewDimension.D2,
                                multisampled: false,
                                sample_class: NumClassFloat,
                                is_block_array: false,
                                non_const_index: false,
                            ),
                        )
                    }
                } else if el.op == SpvOpTypeImage {
                    dim_opt := SpvImageDim(el.w2, el.w4)
                    dim := match dim_opt {
                        some(d) { d }
                        none { fail Invalid(misuse: Misuse.ShaderMismatch, at: el.word_pos) }
                    }
                    // el.w6 == 1 means sampled image, 2 means storage image (cut).
                    if el.w6 == 2 {
                        fail Invalid(misuse: Misuse.ShaderMismatch, at: el.word_pos)
                    }
                    scls := SpvScalarClass(&scr, el.w1)
                    if has_refl {
                        try out_bindings.Push(
                            a.Must(),
                            SpvBinding(
                                set: v.set,
                                binding: v.binding,
                                kind: SpvBindTexture,
                                read_only: true,
                                block_size: 0,
                                dim,
                                multisampled: el.w5 != 0,
                                sample_class: scls,
                                is_block_array: false,
                                non_const_index: false,
                            ),
                        )
                    }
                } else {
                    fail Invalid(misuse: Misuse.ShaderMismatch, at: el.word_pos)
                }
                continue
            }

            // Buffer binding: Uniform+Block = uniform; Uniform+BufferBlock or StorageBuffer+Block = storage.
            is_block := SpvHasDec(&scr, elem_ty, SpvDecBlock)
            is_buf_block := SpvHasDec(&scr, elem_ty, SpvDecBufferBlock)
            var bind_kind := SpvBindStorage
            if v.sc == SpvScUniform && is_block {
                bind_kind = SpvBindUniform
            } else if (v.sc == SpvScUniform && is_buf_block) || (v.sc == SpvScStorageBuffer && is_block) {
                bind_kind = SpvBindStorage
            } else {
                fail Invalid(misuse: Misuse.ShaderMismatch, at: el.word_pos)
            }
            blk_sz := try SpvTypeSize(b, &scr, mut sizes, elem_ty)
            if has_refl {
                try out_bindings.Push(a.Must(), SpvBinding(
                    set: v.set,
                    binding: v.binding,
                    kind: bind_kind,
                    read_only: v.non_writable,
                    block_size: blk_sz,
                    dim: ViewDimension.D2,
                    multisampled: false,
                    sample_class: NumClassFloat,
                    is_block_array: is_arr,
                    non_const_index: v.non_const_index,
                ))
            }
        }
    }

    if has_refl {
        return some(SpirvReflection(
            stage,
            uses_draw_parameters: uses_draw_params,
            local_x,
            local_y,
            local_z,
            push_size,
            bindings: out_bindings,
            inputs: out_inputs,
        ))
    }
    out_bindings.Free(init_alloc)
    out_inputs.Free(init_alloc)
    return none
}

// Dummy fallback allocator never used when has_refl is false (HeapList.New allocates nothing).
NullAllocFallback(): &Alloc {
    return mem.Null()
}

CheckSpirv(b: []u8, stage: Stage, entry: str): Error!void {
    r_opt := try ValidateAndParseSpirv(b, stage, entry, none)
    match r_opt {
        some(r) { r.Free(mem.Null()) }
        none {}
    }
}

ReflectSpirv(a: &Alloc, b: []u8, stage: Stage, entry: str): Error!SpirvReflection from a {
    r := try ValidateAndParseSpirv(b, stage, entry, some(a))
    return r.Must()
}
