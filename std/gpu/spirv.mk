// Why: SPIR-V is the single shader interface for both D3D12 and Vulkan, and
// shader blobs may arrive from untrusted files or callers.
//
// What: bounded O(words + decs log decs) SPIR-V parser and validator
// (CheckSpirv, CheckSpirvWith, and ReflectSpirv), checking header, logical
// layout, ID bounds, NUL-terminated strings, iterative type layout
// (depth <= 64, sizes < 4 GiB, each type sized once per module, array lengths
// read in full from integer constants), duplicate bindings, counter buffers,
// combined samplers, push-constant row straddling, and dynamic array
// non-constant indexing. Past the table caps it fails LimitExceeded rather
// than dropping facts. Decorations are appended in O(1) and sorted once at the
// end of the Annotations section with exact first-wins tie-breaking, so each
// lookup is a binary search. A module that reaches memory or acceleration
// structures by any way but a binding is BadShader: layouts, lifetimes and
// barriers are checked by binding.
//
// How: zero-panic walker over little-endian SPIR-V words. CheckShader runs
// over fixed stack slices (allocates nothing; 1,024 types, 512 int constants,
// 2,048 tracked decorations, 128 globals), while CheckShaderWith and NewShader
// (ReflectSpirv) grow HeapLists dynamically up to 32,768 types, 32,768 int
// constants, 131,072 tracked decorations, and 4,096 globals, freeing all
// temporary scratch via defer on every path including errors.

import std.mem

// Bijective 32-bit mixer to prevent trivial linear-probing collisions on
// untrusted SPIR-V IDs while remaining 100% deterministic.
SpvHashU32(x: u32, mask: int): int {
    var h := x
    h = (h ^ (h >> 16)) *% u32(0x7FEB352D)
    h = (h ^ (h >> 15)) *% u32(0x846CA68B)
    h = h ^ (h >> 16)
    return int(h) & mask
}

SpvHashPair(a: u32, b: u32, mask: int): int {
    return SpvHashU32((a *% u32(0x9E3779B1)) ^ b, mask)
}

SpvScratch.Types(&self): []SpvTypeRec {
    return if self.dynamic { self.d_types.Items() } else { self.f_types[0..self.type_count] }
}

SpvScratch.TypeHash(&self): []i32 {
    return if self.dynamic { self.d_type_hash.Items() } else { self.f_type_hash[..] }
}

SpvScratch.Vars(&self): []SpvVarRec {
    return if self.dynamic { self.d_vars.Items() } else { self.f_vars[0..self.var_count] }
}

SpvScratch.VarHash(&self): []i32 {
    return if self.dynamic { self.d_var_hash.Items() } else { self.f_var_hash[..] }
}

SpvScratch.Decs(&self): []SpvDecRec {
    return if self.dynamic { self.d_decs.Items() } else { self.f_decs[0..self.dec_count] }
}

SpvScratch.Consts(&self): []SpvConstRec {
    return if self.dynamic { self.d_consts.Items() } else { self.f_consts[0..self.const_count] }
}

SpvScratch.ConstHash(&self): []i32 {
    return if self.dynamic { self.d_const_hash.Items() } else { self.f_const_hash[..] }
}

SpvGrowTypeHash(s: mut SpvScratch): OutOfMemory!void {
    old_cap := s.d_type_hash.Len()
    new_cap := if old_cap == 0 { 32 } else { old_cap * 2 }
    try s.d_type_hash.Resize(s.alloc, new_cap, -1)
    sl := s.d_type_hash.ItemsMut()
    for i in 0..old_cap {
        sl[i] = -1
    }
    mask := new_cap - 1
    types := s.d_types.Items()
    for i in 0..s.type_count {
        var h := SpvHashU32(types[i].id, mask)
        for sl[h] >= 0 {
            h = (h + 1) & mask
        }
        sl[h] = Cast[i32](i)
    }
}

SpvAddType(s: mut SpvScratch, rec: SpvTypeRec): Invalid|OutOfMemory!void {
    if SpvFindType(
        &s,
        rec.id,
    ) >= 0 || SpvFindConst(&s, rec.id).IsSome() || SpvFindVar(&s, rec.id) >= 0 {
        fail Invalid(misuse: Misuse.BadShader, at: rec.word_pos)
    }
    max_types := if s.dynamic { SpvMaxTypes } else { SpvFixedMaxTypes }
    if s.type_count >= max_types {
        fail Invalid(misuse: Misuse.LimitExceeded, at: rec.word_pos)
    }
    idx := s.type_count
    if s.dynamic {
        if (idx + 1) * 2 > s.d_type_hash.Len() {
            try SpvGrowTypeHash(s)
        }
        try s.d_types.Push(s.alloc, rec)
        s.type_count += 1
        th := s.d_type_hash.ItemsMut()
        mask := th.Len() - 1
        var h := SpvHashU32(rec.id, mask)
        for th[h] >= 0 {
            h = (h + 1) & mask
        }
        th[h] = Cast[i32](idx)
        return
    }
    s.f_types[idx] = rec
    s.type_count += 1
    mask := s.f_type_hash.Len() - 1
    var h := SpvHashU32(rec.id, mask)
    for s.f_type_hash[h] >= 0 {
        h = (h + 1) & mask
    }
    s.f_type_hash[h] = Cast[i32](idx)
}

SpvFindTypeIn(types: []SpvTypeRec, th: []i32, id: u32): int {
    n := th.Len()
    if n == 0 {
        return -1
    }
    mask := n - 1
    var h := SpvHashU32(id, mask)
    for _ in 0..n {
        slot := int(th[h])
        if slot < 0 {
            return -1
        }
        if types[slot].id == id {
            return slot
        }
        h = (h + 1) & mask
    }
    return -1
}

SpvFindType(s: &SpvScratch, id: u32): int {
    return SpvFindTypeIn(s.Types(), s.TypeHash(), id)
}

SpvFindVar(s: &SpvScratch, id: u32): int {
    vh := s.VarHash()
    n := vh.Len()
    if n == 0 {
        return -1
    }
    vars := s.Vars()
    mask := n - 1
    var h := SpvHashU32(id, mask)
    for _ in 0..n {
        slot := int(vh[h])
        if slot < 0 {
            return -1
        }
        if vars[slot].id == id {
            return slot
        }
        h = (h + 1) & mask
    }
    return -1
}

SpvAllowedGlobalSc(sc: u32): bool {
    return sc == SpvScUniformConstant || sc == SpvScInput || sc == SpvScUniform ||
        sc == SpvScOutput || sc == SpvScWorkgroup || sc == SpvScPrivate ||
        sc == SpvScPushConstant || sc == SpvScStorageBuffer
}

SpvAllowedPointerSc(sc: u32): bool {
    return SpvAllowedGlobalSc(sc) || sc == SpvScFunction
}

struct SpvFlagFrame {
    ti: int
    child_idx: int
}

// Post-pass over all section-4 types:
// 1. Iteratively propagates transitive taint (Accel, Opaque, SampledImg, RayQuery)
//    across all composite types while rejecting type cycles and depth >= 64.
// 2. Validates every OpTypePointer against storage-class and opaque/rayquery rules,
//    closing forward-referenced acceleration structure and opaque-handle bypasses.
SpvValidateTypesSlice(
    b: []u8,
    types: mut []SpvTypeRec,
    th: []i32,
    uses_ray_query: bool,
): Invalid!void {
    var stack: [64]SpvFlagFrame = [Zero[SpvFlagFrame](); 64]
    for root in 0..types.Len() {
        if (types[root].flags & SpvFlagDone) != 0 {
            continue
        }
        var sp := 0
        stack[0] = SpvFlagFrame(ti: root, child_idx: 0)
        types[root].flags |= SpvFlagVisiting
        for sp >= 0 {
            cur := stack[sp].ti
            cidx := stack[sp].child_idx
            op := types[cur].op
            word_pos := types[cur].word_pos
            var child_id: u32 = 0
            var has_child := false
            if op == SpvOpTypeVector || op == SpvOpTypeMatrix || op == SpvOpTypeArray || op == SpvOpTypeRuntimeArray {
                if cidx == 0 {
                    child_id = types[cur].w1
                    has_child = true
                }
            } else if op == SpvOpTypePointer {
                if int(types[cur].wc) < 4 {
                    fail Invalid(misuse: Misuse.BadShader, at: word_pos)
                }
                if cidx == 0 {
                    child_id = types[cur].w2
                    has_child = true
                }
            } else if op == SpvOpTypeStruct {
                mcount := int(types[cur].wc) - 2
                if cidx < mcount {
                    child_id = ReadWord(b, word_pos + 2 + cidx)
                    has_child = true
                }
            }
            if has_child {
                stack[sp].child_idx = cidx + 1
                ci := SpvFindTypeIn(types[..], th, child_id)
                if ci < 0 {
                    fail Invalid(misuse: Misuse.BadShader, at: word_pos)
                }
                // Logical addressing forbids pointers inside composites or pointers to pointers.
                if types[ci].op == SpvOpTypePointer {
                    fail Invalid(misuse: Misuse.BadShader, at: word_pos)
                }
                cf := types[ci].flags
                if (cf & SpvFlagVisiting) != 0 {
                    fail Invalid(misuse: Misuse.BadShader, at: word_pos)
                }
                if (cf & SpvFlagDone) != 0 {
                    types[cur].flags |= cf & SpvFlagTaintMask
                    continue
                }
                if sp + 1 >= SpirvMaxTypeDepth {
                    fail Invalid(misuse: Misuse.BadShader, at: word_pos)
                }
                types[ci].flags |= SpvFlagVisiting
                sp += 1
                stack[sp] = SpvFlagFrame(ti: ci, child_idx: 0)
                continue
            }
            if op == SpvOpTypeAccelerationStructure {
                if !uses_ray_query {
                    fail Invalid(misuse: Misuse.BadShader, at: word_pos)
                }
                types[cur].flags |= SpvFlagAccel | SpvFlagOpaque
            } else if op == SpvOpTypeImage || op == SpvOpTypeSampler {
                types[cur].flags |= SpvFlagOpaque
            } else if op == SpvOpTypeSampledImage {
                ci := SpvFindTypeIn(types[..], th, types[cur].w1)
                if ci < 0 || types[ci].op != SpvOpTypeImage {
                    fail Invalid(misuse: Misuse.BadShader, at: word_pos)
                }
                types[cur].flags |= SpvFlagOpaque | SpvFlagSampledImg
            } else if op == SpvOpTypeRayQuery {
                if !uses_ray_query {
                    fail Invalid(misuse: Misuse.BadShader, at: word_pos)
                }
                types[cur].flags |= SpvFlagRayQuery
            }
            done_taint := types[cur].flags & SpvFlagTaintMask
            types[cur].flags = (types[cur].flags & ~SpvFlagVisiting) | SpvFlagDone
            sp -= 1
            if sp >= 0 {
                types[stack[sp].ti].flags |= done_taint
            }
        }
    }

    for ti in 0..types.Len() {
        t := types[ti]
        if t.op != SpvOpTypePointer {
            continue
        }
        if int(t.wc) < 4 {
            fail Invalid(misuse: Misuse.BadShader, at: t.word_pos)
        }
        sc := t.w1
        if !SpvAllowedPointerSc(sc) {
            fail Invalid(misuse: Misuse.BadShader, at: t.word_pos)
        }
        pi := SpvFindTypeIn(types[..], th, t.w2)
        if pi < 0 {
            fail Invalid(misuse: Misuse.BadShader, at: t.word_pos)
        }
        pflags := types[pi].flags
        // Combined samplers (OpTypeSampledImage) are forbidden behind any pointer.
        if (pflags & SpvFlagSampledImg) != 0 {
            fail Invalid(misuse: Misuse.ShaderMismatch, at: t.word_pos)
        }
        // Opaque handles (Image, Sampler, Accel) are only valid in UniformConstant.
        if sc != SpvScUniformConstant && (pflags & SpvFlagOpaque) != 0 {
            fail Invalid(misuse: Misuse.BadShader, at: t.word_pos)
        }
        // RayQuery objects may only live in Function or Private storage with RayQuery capability.
        if (pflags & SpvFlagRayQuery) != 0 {
            if !uses_ray_query || (sc != SpvScFunction && sc != SpvScPrivate) {
                fail Invalid(misuse: Misuse.BadShader, at: t.word_pos)
            }
        }
    }
}

SpvValidateTypesAndPointers(b: []u8, s: mut SpvScratch, uses_ray_query: bool): Invalid!void {
    if s.dynamic {
        try SpvValidateTypesSlice(b, s.d_types.ItemsMut(), s.d_type_hash.Items(), uses_ray_query)
    } else {
        try SpvValidateTypesSlice(
            b,
            mut s.f_types[0..s.type_count],
            s.f_type_hash[..],
            uses_ray_query,
        )
    }
}

SpvGrowConstHash(s: mut SpvScratch): OutOfMemory!void {
    old_cap := s.d_const_hash.Len()
    new_cap := if old_cap == 0 { 32 } else { old_cap * 2 }
    try s.d_const_hash.Resize(s.alloc, new_cap, -1)
    sl := s.d_const_hash.ItemsMut()
    for i in 0..old_cap {
        sl[i] = -1
    }
    mask := new_cap - 1
    consts := s.d_consts.Items()
    for i in 0..s.const_count {
        var h := SpvHashU32(consts[i].id, mask)
        for sl[h] >= 0 {
            h = (h + 1) & mask
        }
        sl[h] = Cast[i32](i)
    }
}

SpvAddConst(s: mut SpvScratch, id: u32, val: int, at: int): Invalid|OutOfMemory!void {
    if SpvFindConst(&s, id).IsSome() || SpvFindType(&s, id) >= 0 || SpvFindVar(&s, id) >= 0 {
        fail Invalid(misuse: Misuse.BadShader, at)
    }
    max_consts := if s.dynamic { SpvMaxIntConsts } else { SpvFixedMaxIntConsts }
    if s.const_count >= max_consts {
        fail Invalid(misuse: Misuse.LimitExceeded, at)
    }
    idx := s.const_count
    rec := SpvConstRec(val, id)
    if s.dynamic {
        if (idx + 1) * 2 > s.d_const_hash.Len() {
            try SpvGrowConstHash(s)
        }
        try s.d_consts.Push(s.alloc, rec)
        s.const_count += 1
        ch := s.d_const_hash.ItemsMut()
        mask := ch.Len() - 1
        var h := SpvHashU32(id, mask)
        for ch[h] >= 0 {
            h = (h + 1) & mask
        }
        ch[h] = Cast[i32](idx)
        return
    }
    s.f_consts[idx] = rec
    s.const_count += 1
    mask := s.f_const_hash.Len() - 1
    var h := SpvHashU32(id, mask)
    for s.f_const_hash[h] >= 0 {
        h = (h + 1) & mask
    }
    s.f_const_hash[h] = Cast[i32](idx)
}

// Records the OpConstant or OpSpecConstant at pos when its type is an integer,
// the only constants the reader looks up (array lengths, access-chain
// indices). Its type must be declared already. The value is kept as a
// length: any negative value as -1, and any value past SpirvMaxTypeSize as
// SpirvMaxTypeSize + 1.
SpvAddIntConst(s: mut SpvScratch, b: []u8, pos: int, wc: int): Invalid|OutOfMemory!void {
    rid := ReadWord(b, pos + 2)
    if SpvFindType(&s, rid) >= 0 || SpvFindConst(&s, rid).IsSome() || SpvFindVar(&s, rid) >= 0 {
        fail Invalid(misuse: Misuse.BadShader, at: pos)
    }
    ti := SpvFindType(&s, ReadWord(b, pos + 1))
    if ti < 0 {
        fail Invalid(misuse: Misuse.BadShader, at: pos)
    }
    ty := s.Types()[ti]
    if ty.op != SpvOpTypeInt {
        return
    }
    width := ty.w1
    if width == 0 || width > 64 || width % 8 != 0 {
        fail Invalid(misuse: Misuse.BadShader, at: pos)
    }
    words := if width > 32 { 2 } else { 1 }
    signed := ty.w2 != 0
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
    ch := s.ConstHash()
    n := ch.Len()
    if n == 0 {
        return none
    }
    consts := s.Consts()
    mask := n - 1
    var h := SpvHashU32(id, mask)
    for _ in 0..n {
        slot := int(ch[h])
        if slot < 0 {
            return none
        }
        if consts[slot].id == id {
            return some(consts[slot].val)
        }
        h = (h + 1) & mask
    }
    return none
}

SpvGrowVarHash(s: mut SpvScratch): OutOfMemory!void {
    old_cap := s.d_var_hash.Len()
    new_cap := if old_cap == 0 { 32 } else { old_cap * 2 }
    try s.d_var_hash.Resize(s.alloc, new_cap, -1)
    sl := s.d_var_hash.ItemsMut()
    for i in 0..old_cap {
        sl[i] = -1
    }
    mask := new_cap - 1
    vars := s.d_vars.Items()
    for i in 0..s.var_count {
        var h := SpvHashU32(vars[i].id, mask)
        for sl[h] >= 0 {
            h = (h + 1) & mask
        }
        sl[h] = Cast[i32](i)
    }
}

SpvAddVar(s: mut SpvScratch, rec: SpvVarRec, at: int): Invalid|OutOfMemory!void {
    if SpvFindVar(
        &s,
        rec.id,
    ) >= 0 || SpvFindType(&s, rec.id) >= 0 || SpvFindConst(&s, rec.id).IsSome() {
        fail Invalid(misuse: Misuse.BadShader, at)
    }
    max_vars := if s.dynamic { SpvMaxGlobals } else { SpvFixedMaxGlobals }
    if s.var_count >= max_vars {
        fail Invalid(misuse: Misuse.LimitExceeded, at)
    }
    idx := s.var_count
    if s.dynamic {
        if (idx + 1) * 2 > s.d_var_hash.Len() {
            try SpvGrowVarHash(s)
        }
        try s.d_vars.Push(s.alloc, rec)
        s.var_count += 1
        vh := s.d_var_hash.ItemsMut()
        mask := vh.Len() - 1
        var h := SpvHashU32(rec.id, mask)
        for vh[h] >= 0 {
            h = (h + 1) & mask
        }
        vh[h] = Cast[i32](idx)
        return
    }
    s.f_vars[idx] = rec
    s.var_count += 1
    mask := s.f_var_hash.Len() - 1
    var h := SpvHashU32(rec.id, mask)
    for s.f_var_hash[h] >= 0 {
        h = (h + 1) & mask
    }
    s.f_var_hash[h] = Cast[i32](idx)
}

SpvMarkVarNonConstSlice(vars: mut []SpvVarRec, vh: []i32, base_id: u32) {
    n := vh.Len()
    if n == 0 {
        return
    }
    mask := n - 1
    var h := SpvHashU32(base_id, mask)
    for _ in 0..n {
        slot := int(vh[h])
        if slot < 0 {
            return
        }
        if vars[slot].id == base_id {
            vars[slot].non_const_index = true
        }
        h = (h + 1) & mask
    }
}

SpvMarkVarNonConst(s: mut SpvScratch, base_id: u32) {
    if s.dynamic {
        SpvMarkVarNonConstSlice(s.d_vars.ItemsMut(), s.d_var_hash.Items(), base_id)
    } else {
        SpvMarkVarNonConstSlice(mut s.f_vars[0..s.var_count], s.f_var_hash[..], base_id)
    }
}

SpvClearVarHash(s: mut SpvScratch) {
    if s.dynamic {
        vh := s.d_var_hash.ItemsMut()
        for i in 0..vh.Len() {
            vh[i] = -1
        }
    } else {
        for i in 0..s.f_var_hash.Len() {
            s.f_var_hash[i] = -1
        }
    }
}

SpvCheckSetBinding(
    vars: []SpvVarRec,
    vh: mut []i32,
    vi: int,
    set: u32,
    binding: u32,
): Invalid!void {
    n := vh.Len()
    mask := n - 1
    var h := SpvHashPair(set, binding, mask)
    for _ in 0..n {
        slot := int(vh[h])
        if slot < 0 {
            vh[h] = Cast[i32](vi)
            return
        }
        if vars[slot].set == set && vars[slot].binding == binding {
            fail Invalid(misuse: Misuse.ShaderMismatch, at: int(binding))
        }
        h = (h + 1) & mask
    }
    fail Invalid(misuse: Misuse.LimitExceeded, at: int(binding))
}

SpvRecordSetBinding(s: mut SpvScratch, vi: int, set: u32, binding: u32): Invalid!void {
    if s.dynamic {
        try SpvCheckSetBinding(s.d_vars.Items(), s.d_var_hash.ItemsMut(), vi, set, binding)
    } else {
        try SpvCheckSetBinding(s.f_vars[0..s.var_count], mut s.f_var_hash[..], vi, set, binding)
    }
}

// Whether the reader ever looks dec up; only those decorations are recorded.
SpvDecRead(dec: u32): bool {
    return dec == SpvDecBlock || dec == SpvDecBufferBlock || dec == SpvDecRowMajor ||
        dec == SpvDecArrayStride || dec == SpvDecMatrixStride || dec == SpvDecBuiltIn ||
        dec == SpvDecNonWritable || dec == SpvDecLocation || dec == SpvDecBinding ||
        dec == SpvDecDescriptorSet || dec == SpvDecOffset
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

// Strict total order on SpvDecRec preserving exact first-wins order via order.
SpvDecLess(a: &SpvDecRec, b: &SpvDecRec): bool {
    if a.target != b.target {
        return a.target < b.target
    }
    if a.member != b.member {
        return a.member < b.member
    }
    if a.dec != b.dec {
        return a.dec < b.dec
    }
    return a.order < b.order
}

// Appends a tracked decoration in O(1); decorations are sorted once at the end
// of the Annotations section.
SpvAddDec(s: mut SpvScratch, rec: SpvDecRec, at: int): Invalid|OutOfMemory!void {
    if !SpvDecRead(rec.dec) {
        return
    }
    max_decs := if s.dynamic { SpvMaxDecorations } else { SpvFixedMaxDecorations }
    if s.dec_count >= max_decs {
        fail Invalid(misuse: Misuse.LimitExceeded, at)
    }
    var item := rec
    item.order = Cast[u32](s.dec_count)
    if s.dynamic {
        try s.d_decs.Push(s.alloc, item)
    } else {
        s.f_decs[s.dec_count] = item
    }
    s.dec_count += 1
    s.decs_sorted = false
}

SpvSortDecs(s: mut SpvScratch) {
    if s.dec_count > 1 {
        if s.dynamic {
            var sl := s.d_decs.ItemsMut()
            sl.Sort(SpvDecLess)
        } else {
            var sl := mut s.f_decs[0..s.dec_count]
            sl.Sort(SpvDecLess)
        }
    }
    s.decs_sorted = true
}

// The value of the first decoration (target, member, dec), by binary search.
SpvFindDec(s: &SpvScratch, target: u32, member: i32, dec: u32): ?u32 {
    decs := s.Decs()
    var lo := 0
    var hi := decs.Len()
    for lo < hi {
        mid := (lo + hi) / 2
        if SpvDecBefore(&decs[mid], target, member, dec) {
            lo = mid + 1
        } else {
            hi = mid
        }
    }
    if lo < decs.Len() && decs[lo].target == target && decs[lo].member == member && decs[lo].dec == dec {
        return some(decs[lo].val)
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
// size of s.Types()[ti], or -1 before it is known; the caller keeps it for the
// whole module, so each type is walked once however many members, bindings
// or push-constant members share it. An array length must be a positive
// integer OpConstant or OpSpecConstant.
SpvTypeSize(b: []u8, s: &SpvScratch, sizes: mut []int, root_id: u32): Invalid!int {
    var stack: [64]SpvSizeFrame = [Zero[SpvSizeFrame](); 64]
    var sp := 0
    stack[0] = SpvSizeFrame(type_id: root_id, step: 0, acc_size: 0, member_idx: 0)
    var last_result := 0
    types := s.Types()
    for sp >= 0 {
        ti := SpvFindType(s, stack[sp].type_id)
        if ti < 0 {
            fail Invalid(misuse: Misuse.BadShader, at: -1)
        }
        t := &types[ti]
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
            mcount := int(t.wc) - 2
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
                var member_sz := last_result
                mid_cur := ReadWord(b, t.word_pos + 2 + mi)
                mti_cur := SpvFindType(s, mid_cur)
                if mti_cur >= 0 && types[mti_cur].op == SpvOpTypeMatrix {
                    match SpvGetMemberDecVal(s, t.id, mi, SpvDecMatrixStride) {
                        some(ms_u32) {
                            mstride := int(ms_u32)
                            if mstride <= 0 {
                                fail Invalid(misuse: Misuse.ShaderMismatch, at: t.word_pos)
                            }
                            cols := int(types[mti_cur].w2)
                            col_ti := SpvFindType(s, types[mti_cur].w1)
                            if col_ti < 0 || sizes[col_ti] < 0 {
                                fail Invalid(misuse: Misuse.BadShader, at: t.word_pos)
                            }
                            var major_cnt := cols
                            var major_sz := sizes[col_ti]
                            if SpvHasMemberDec(s, t.id, mi, SpvDecRowMajor) {
                                if types[col_ti].op != SpvOpTypeVector {
                                    fail Invalid(misuse: Misuse.BadShader, at: t.word_pos)
                                }
                                rows := int(types[col_ti].w2)
                                elem_ti := SpvFindType(s, types[col_ti].w1)
                                if rows < 2 || rows > 4 || elem_ti < 0 || sizes[elem_ti] < 0 {
                                    fail Invalid(misuse: Misuse.BadShader, at: t.word_pos)
                                }
                                major_cnt = rows
                                major_sz = try SpvSizeMul(sizes[elem_ti], cols, t.word_pos)
                            }
                            span_before_last := try SpvSizeMul(major_cnt - 1, mstride, t.word_pos)
                            member_sz = try SpvSizeAdd(span_before_last, major_sz, t.word_pos)
                        }
                        none {}
                    }
                }
                moff := int(SpvGetMemberDecVal(
                    s,
                    t.id,
                    mi,
                    SpvDecOffset,
                ) else { Trunc[u32](stack[sp].acc_size) })
                end_off := try SpvSizeAdd(moff, member_sz, t.word_pos)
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
SpvCheckPushConstant(b: []u8, s: &SpvScratch, sizes: mut []int, struct_id: u32): Invalid!int {
    types := s.Types()
    ti := SpvFindType(s, struct_id)
    if ti < 0 || types[ti].op != SpvOpTypeStruct {
        fail Invalid(misuse: Misuse.ShaderMismatch, at: -1)
    }
    t := &types[ti]
    mcount := int(t.wc) - 2
    var max_end := 0
    for mi in 0..mcount {
        mid := ReadWord(b, t.word_pos + 2 + mi)
        mti := SpvFindType(s, mid)
        if mti < 0 {
            fail Invalid(misuse: Misuse.BadShader, at: t.word_pos)
        }
        mt := &types[mti]
        if mt.op == SpvOpTypeArray || mt.op == SpvOpTypeRuntimeArray || mt.op == SpvOpTypeStruct {
            fail Invalid(misuse: Misuse.ShaderMismatch, at: mt.word_pos)
        }
        off := int(SpvGetMemberDecVal(s, struct_id, mi, SpvDecOffset) else { Trunc[u32](max_end) })
        msz := try SpvTypeSize(b, s, sizes, mid)
        var member_sz := msz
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
                var major_cnt := cols
                var major_sz := col_sz
                if SpvHasMemberDec(s, struct_id, mi, SpvDecRowMajor) {
                    col_ti := SpvFindType(s, mt.w1)
                    if col_ti < 0 || types[col_ti].op != SpvOpTypeVector {
                        fail Invalid(misuse: Misuse.BadShader, at: mt.word_pos)
                    }
                    rows := int(types[col_ti].w2)
                    if rows < 2 || rows > 4 {
                        fail Invalid(misuse: Misuse.BadShader, at: mt.word_pos)
                    }
                    elem_sz := try SpvTypeSize(b, s, sizes, types[col_ti].w1)
                    major_cnt = rows
                    major_sz = try SpvSizeMul(elem_sz, cols, mt.word_pos)
                }
                if mstride <= 0 || major_sz <= 0 || major_sz > 16 {
                    fail Invalid(misuse: Misuse.ShaderMismatch, at: mt.word_pos)
                }
                for c in 0..major_cnt {
                    c_off_rel := try SpvSizeMul(c, mstride, mt.word_pos)
                    coff := try SpvSizeAdd(off, c_off_rel, mt.word_pos)
                    cend := try SpvSizeAdd(coff, major_sz, mt.word_pos)
                    if (coff / 16) != ((cend - 1) / 16) {
                        fail Invalid(misuse: Misuse.ShaderMismatch, at: mt.word_pos)
                    }
                }
                span_before_last := try SpvSizeMul(major_cnt - 1, mstride, mt.word_pos)
                member_sz = try SpvSizeAdd(span_before_last, major_sz, mt.word_pos)
            } else {
                end_chk := try SpvSizeAdd(off, msz, mt.word_pos)
                if (off / 16) != ((end_chk - 1) / 16) {
                    fail Invalid(misuse: Misuse.ShaderMismatch, at: mt.word_pos)
                }
            }
        }
        end := try SpvSizeAdd(off, member_sz, mt.word_pos)
        if end > max_end {
            max_end = end
        }
    }
    return max_end
}

SpvScalarClass(s: &SpvScratch, type_id: u32): u8 {
    types := s.Types()
    var cur := type_id
    for _ in 0..8 {
        ti := SpvFindType(s, cur)
        if ti < 0 {
            return NumClassFloat
        }
        t := &types[ti]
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
    if dim == 2 && arrayed == 0 {
        return some(ViewDimension.D3)
    }
    if dim == 3 {
        return if arrayed != 0 { some(ViewDimension.CubeArray) } else { some(ViewDimension.Cube) }
    }
    return none
}

SpvImageFormatToTextureFormat(fmt: u32): ?TextureFormat {
    return match fmt {
        1 { some(TextureFormat.Rgba32Float) }
        2 { some(TextureFormat.Rgba16Float) }
        3 { some(TextureFormat.R32Float) }
        4 { some(TextureFormat.Rgba8Unorm) }
        5 { some(TextureFormat.Rgba8Snorm) }
        6 { some(TextureFormat.Rg32Float) }
        7 { some(TextureFormat.Rg16Float) }
        8 { some(TextureFormat.Rg11b10Ufloat) }
        9 { some(TextureFormat.R16Float) }
        11 { some(TextureFormat.Rgb10a2Unorm) }
        13 { some(TextureFormat.Rg8Unorm) }
        15 { some(TextureFormat.R8Unorm) }
        18 { some(TextureFormat.Rg8Snorm) }
        20 { some(TextureFormat.R8Snorm) }
        22 { some(TextureFormat.Rgba16Sint) }
        23 { some(TextureFormat.Rgba8Sint) }
        24 { some(TextureFormat.R32Sint) }
        27 { some(TextureFormat.Rg8Sint) }
        28 { some(TextureFormat.R16Sint) }
        29 { some(TextureFormat.R8Sint) }
        30 { some(TextureFormat.Rgba32Uint) }
        31 { some(TextureFormat.Rgba16Uint) }
        32 { some(TextureFormat.Rgba8Uint) }
        33 { some(TextureFormat.R32Uint) }
        35 { some(TextureFormat.Rg32Uint) }
        37 { some(TextureFormat.Rg8Uint) }
        38 { some(TextureFormat.R16Uint) }
        39 { some(TextureFormat.R8Uint) }
        _ { none }
    }
}

// Logical layout section index (1..5), or 0 for error.
SpvSectionOf(op: u16): int {
    return match op {
        17 | 10 | 11 | 14 | 15 | 16 | 331 { 1 }
        7 | 2 | 3 | 4 | 5 | 6 | 330 { 2 }
        71 | 72 | 73 | 74 | 75 | 332 | 5632 | 5633 { 3 }
        19 | 20 | 21 | 22 | 23 | 24 | 25 | 26 | 27 | 28 | 29 | 30 | 32 | 33 |
            41 | 42 | 43 | 44 | 46 | 48 | 49 | 50 | 51 | 52 | 59 | 4472 | 5341 { 4 }
        _ { 5 }
    }
}

SpvCheckHeader(b: []u8): Invalid!u32 {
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
    return bound
}

ValidateSpirvCore(
    b: []u8,
    bound: u32,
    stage: Stage,
    entry: str,
    scr: mut SpvScratch,
    f_sizes: mut []int,
    out_alloc: ?&Alloc,
): Error!?SpirvReflection from out_alloc {
    total_words := b.Len() / 4
    want_model := SpvStageToExecModel(stage)
    var seen_any_entry := false
    var seen_stage_entry := false
    var seen_matching_entry := false
    var target_entry_id: u32 = 0
    var uses_draw_params := false
    var uses_num_workgroups := false
    var uses_ray_query := false
    var uses_inf_nan := false
    var uses_f16_arith := false
    var uses_f16_storage := false
    var uses_f16_uniform := false
    var subgroup_ops: u32 = 0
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
        is_fn_var := op == SpvOpVariable && wc >= 4 && ReadWord(b, pos + 3) == SpvScFunction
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
        if !scr.decs_sorted && (seen_function || max_section > 3) {
            SpvSortDecs(scr)
        }

        if SpvOpLeavesBindings(op) || (op == SpvOpSpecConstantOp && wc >= 4 && SpvOpLeavesBindings(Trunc[u16](ReadWord(
            b,
            pos + 3,
        )))) {
            fail Invalid(misuse: Misuse.BadShader, at: pos)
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
            capability := ReadWord(b, pos + 1)
            if SpvCapabilityLeavesBindings(capability) {
                fail Invalid(misuse: Misuse.BadShader, at: pos)
            }
            if capability == SpvCapDrawParameters {
                uses_draw_params = true
            } else if capability == SpvCapRayQuery {
                uses_ray_query = true
            } else if capability == SpvCapSignedZeroInfNanPreserve {
                uses_inf_nan = true
            } else if capability == SpvCapFloat16 {
                uses_f16_arith = true
            } else if capability == SpvCapStorageBuffer16Bit {
                uses_f16_storage = true
            } else if capability == SpvCapUniformAndStorageBuffer16Bit {
                uses_f16_uniform = true
            } else if capability == SpvCapGroupNonUniform {
                subgroup_ops |= SubgroupOpBasic
            } else if capability == SpvCapGroupNonUniformVote {
                subgroup_ops |= SubgroupOpVote
            } else if capability == SpvCapGroupNonUniformArithmetic {
                subgroup_ops |= SubgroupOpArithmetic
            } else if capability == SpvCapGroupNonUniformBallot {
                subgroup_ops |= SubgroupOpBallot
            } else if capability == SpvCapGroupNonUniformShuffle {
                subgroup_ops |= SubgroupOpShuffle
            } else if capability == SpvCapGroupNonUniformShuffleRelative {
                subgroup_ops |= SubgroupOpShuffleRelative
            } else if capability == SpvCapGroupNonUniformClustered {
                subgroup_ops |= SubgroupOpClustered
            } else if capability == SpvCapGroupNonUniformQuad {
                subgroup_ops |= SubgroupOpQuad
            }
        } else if op == SpvOpMemoryModel {
            // Every addressing model but Logical, 0, lets a number be a pointer.
            if wc < 3 || ReadWord(b, pos + 1) != 0 {
                fail Invalid(misuse: Misuse.BadShader, at: pos)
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
            } else if mode == SpvModeSignedZeroInfNanPreserve {
                // Drivers answer for each width; only 32 bits can be asked for.
                if wc < 4 || ReadWord(b, pos + 3) != 32 {
                    fail Invalid(misuse: Misuse.BadShader, at: pos)
                }
                uses_inf_nan = true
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
            try SpvAddDec(scr, SpvDecRec(target: tgt, member: -1, dec, val, order: 0), pos)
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
            try SpvAddDec(scr, SpvDecRec(target: tgt, member: mem, dec, val, order: 0), pos)
        } else if op == SpvOpDecorateId {
            if wc >= 3 && ReadWord(b, pos + 2) == SpvDecCounterBuffer {
                fail Invalid(misuse: Misuse.ShaderMismatch, at: pos)
            }
            fail Invalid(misuse: Misuse.BadShader, at: pos)
        } else if op == SpvOpDecorationGroup || op == SpvOpGroupDecorate || op == SpvOpGroupMemberDecorate {
            fail Invalid(misuse: Misuse.BadShader, at: pos)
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
            w7 := if wc >= 9 { ReadWord(b, pos + 8) } else { u32(0) }
            // Check type operand ID bounds for pointer, vector, matrix, image, sampled image, array, struct.
            if op == SpvOpTypeVector || op == SpvOpTypeMatrix {
                if wc < 4 || w1 >= bound { fail Invalid(misuse: Misuse.BadShader, at: pos) }
            } else if op == SpvOpTypeRuntimeArray || op == SpvOpTypeSampledImage {
                if wc < 3 || w1 >= bound { fail Invalid(misuse: Misuse.BadShader, at: pos) }
            } else if op == SpvOpTypePointer {
                if wc < 4 || w2 >= bound { fail Invalid(misuse: Misuse.BadShader, at: pos) }
            } else if op == SpvOpTypeImage {
                if wc < 9 || w1 >= bound { fail Invalid(misuse: Misuse.BadShader, at: pos) }
            } else if op == SpvOpTypeArray {
                if wc < 4 || w1 >= bound || w2 >= bound { fail Invalid(
                    misuse: Misuse.BadShader,
                    at: pos,
                ) }
            } else if op == SpvOpTypeStruct {
                for wi in 2..wc {
                    if ReadWord(
                        b,
                        pos + wi,
                    ) >= bound { fail Invalid(misuse: Misuse.BadShader, at: pos) }
                }
            }
            try SpvAddType(
                scr,
                SpvTypeRec(
                    word_pos: pos,
                    id: rid,
                    w1,
                    w2,
                    w3,
                    w4,
                    w5,
                    w6,
                    w7,
                    wc: Cast[i32](wc),
                    op,
                    flags: 0,
                ),
            )
        } else if op == SpvOpConstant {
            if wc < 4 { fail Invalid(misuse: Misuse.BadShader, at: pos) }
            if ReadWord(b, pos + 1) >= bound { fail Invalid(misuse: Misuse.BadShader, at: pos) }
            try SpvAddIntConst(scr, b, pos, wc)
        } else if op == SpvOpConstantTrue || op == SpvOpConstantFalse || op == SpvOpConstantNull || op == SpvOpSpecConstant || op == SpvOpSpecConstantTrue || op == SpvOpSpecConstantFalse || op == SpvOpConstantComposite || op == SpvOpSpecConstantComposite || op == SpvOpSpecConstantOp {
            if wc < 3 { fail Invalid(misuse: Misuse.BadShader, at: pos) }
            if ReadWord(b, pos + 1) >= bound { fail Invalid(misuse: Misuse.BadShader, at: pos) }
            if op == SpvOpSpecConstant {
                try SpvAddIntConst(scr, b, pos, wc)
            } else {
                cid := ReadWord(b, pos + 2)
                if SpvFindType(
                    &scr,
                    cid,
                ) >= 0 || SpvFindConst(&scr, cid).IsSome() || SpvFindVar(&scr, cid) >= 0 {
                    fail Invalid(misuse: Misuse.BadShader, at: pos)
                }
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
                if !SpvAllowedGlobalSc(sc) {
                    fail Invalid(misuse: Misuse.BadShader, at: pos)
                }
                set_v := SpvGetDecVal(&scr, vid, SpvDecDescriptorSet)
                bind_v := SpvGetDecVal(&scr, vid, SpvDecBinding)
                loc_v := SpvGetDecVal(&scr, vid, SpvDecLocation)
                loc_i := match loc_v {
                    some(l) { Trunc[i32](l) }
                    none { -1 }
                }
                try SpvAddVar(
                    scr,
                    SpvVarRec(
                        id: vid,
                        ptr_type: pty,
                        sc,
                        set: set_v else { u32(0) },
                        binding: bind_v else { u32(0) },
                        location: loc_i,
                        has_set: set_v.IsSome(),
                        has_binding: bind_v.IsSome(),
                        has_builtin: SpvHasDec(&scr, vid, SpvDecBuiltIn),
                        non_writable: SpvHasDec(&scr, vid, SpvDecNonWritable),
                        non_const_index: false,
                    ),
                    pos,
                )
            } else {
                if SpvFindType(
                    &scr,
                    vid,
                ) >= 0 || SpvFindConst(&scr, vid).IsSome() || SpvFindVar(&scr, vid) >= 0 {
                    fail Invalid(misuse: Misuse.BadShader, at: pos)
                }
                fn_pti := SpvFindType(&scr, pty)
                if fn_pti < 0 || scr.Types()[fn_pti].op != SpvOpTypePointer || scr.Types()[fn_pti].w1 != SpvScFunction {
                    fail Invalid(misuse: Misuse.BadShader, at: pos)
                }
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
                    SpvMarkVarNonConst(scr, base_id)
                }
            }
        }

        pos += wc
    }

    // Post-parse transitive taint propagation (with cycle detection) and pointer validation.
    try SpvValidateTypesAndPointers(b, scr, uses_ray_query)

    if !seen_any_entry {
        fail Invalid(misuse: Misuse.BadShader, at: -1)
    }
    if !seen_stage_entry {
        fail Invalid(misuse: Misuse.StageMismatch, at: -1)
    }
    if !seen_matching_entry {
        fail Invalid(misuse: Misuse.ShaderMismatch, at: -1)
    }
    if !scr.decs_sorted {
        SpvSortDecs(scr)
    }

    // Resolve global variables, check duplicate (set, binding), push constants, and inputs.
    var seen_push := false
    var push_size := 0

    // When out_alloc is some, populate reflection lists; otherwise validate in place.
    var has_refl := false
    init_alloc := match out_alloc {
        some(al) { al }
        none { NullAllocFallback() }
    }
    var out_bindings := HeapList[SpvBinding].New(init_alloc)
    onerr out_bindings.Free(init_alloc)
    var out_inputs := HeapList[SpvVertexInput].New(init_alloc)
    onerr out_inputs.Free(init_alloc)
    match out_alloc {
        some(_) { has_refl = true }
        none {}
    }

    // Reuse var_hash for O(1) duplicate (set, binding) detection across all globals.
    SpvClearVarHash(scr)

    // Type sizes, shared by every block and the push-constant block (linear-time memoized).
    var d_sizes := HeapList[int].New(scr.alloc)
    defer d_sizes.Free(scr.alloc)
    if scr.dynamic && scr.type_count > 0 {
        try d_sizes.Resize(scr.alloc, scr.type_count, -1)
    }
    sizes := if scr.dynamic { d_sizes.ItemsMut() } else { mut f_sizes[0..scr.type_count] }

    for vi in 0..scr.var_count {
        v := scr.Vars()[vi]
        if !SpvAllowedGlobalSc(v.sc) {
            fail Invalid(misuse: Misuse.BadShader, at: -1)
        }
        pti := SpvFindType(&scr, v.ptr_type)
        if pti < 0 || scr.Types()[pti].op != SpvOpTypePointer || scr.Types()[pti].w1 != v.sc {
            fail Invalid(misuse: Misuse.BadShader, at: -1)
        }
        pointee := scr.Types()[pti].w2
        var elem_ty := pointee
        var is_arr := false
        eti := SpvFindType(&scr, pointee)
        if eti < 0 {
            fail Invalid(misuse: Misuse.BadShader, at: -1)
        }
        if scr.Types()[eti].op == SpvOpTypeArray || scr.Types()[eti].op == SpvOpTypeRuntimeArray {
            elem_ty = scr.Types()[eti].w1
            is_arr = true
        }

        if v.sc == SpvScPushConstant {
            if seen_push || is_arr {
                fail Invalid(misuse: Misuse.ShaderMismatch, at: -1)
            }
            seen_push = true
            push_size = try SpvCheckPushConstant(b, &scr, sizes, elem_ty)
            continue
        }

        // Thread-private and workgroup globals are not descriptor resources.
        if v.sc == SpvScPrivate || v.sc == SpvScWorkgroup {
            continue
        }

        if v.sc == SpvScInput {
            if stage == Stage.Compute {
                match SpvGetDecVal(&scr, v.id, SpvDecBuiltIn) {
                    some(bi) {
                        if bi == SpvBuiltInNumWorkgroups {
                            uses_num_workgroups = true
                        }
                    }
                    none {}
                }
                if scr.Types()[eti].op == SpvOpTypeStruct {
                    pt := scr.Types()[eti]
                    mcount := int(pt.wc) - 2
                    for mi in 0..mcount {
                        match SpvGetMemberDecVal(&scr, pt.id, mi, SpvDecBuiltIn) {
                            some(bi) {
                                if bi == SpvBuiltInNumWorkgroups {
                                    uses_num_workgroups = true
                                }
                            }
                            none {}
                        }
                    }
                }
            }
            if stage == Stage.Vertex && !v.has_builtin && v.location >= 0 {
                cls := SpvScalarClass(&scr, pointee)
                if has_refl {
                    try out_inputs.Push(
                        out_alloc.Must(),
                        SpvVertexInput(location: int(v.location), num_class: cls),
                    )
                }
            }
            continue
        }

        if v.sc == SpvScOutput {
            continue
        }

        if v.sc == SpvScUniform || v.sc == SpvScStorageBuffer || v.sc == SpvScUniformConstant {
            if !v.has_set || !v.has_binding {
                fail Invalid(misuse: Misuse.BadShader, at: -1)
            }
            // Duplicate (set, binding) check: DXC ignores register class when assigning SPIR-V bindings.
            try SpvRecordSetBinding(scr, vi, v.set, v.binding)

            el_idx := SpvFindType(&scr, elem_ty)
            if el_idx < 0 {
                fail Invalid(misuse: Misuse.BadShader, at: -1)
            }
            el := scr.Types()[el_idx]

            if v.sc == SpvScUniformConstant {
                if el.op == SpvOpTypeSampler {
                    if has_refl {
                        try out_bindings.Push(
                            out_alloc.Must(),
                            SpvBinding(
                                set: v.set,
                                binding: v.binding,
                                kind: SpvBindSampler,
                                read_only: true,
                                block_size: 0,
                                dim: ViewDimension.D2,
                                multisampled: false,
                                sample_class: NumClassFloat,
                                storage_format: TextureFormat.Rgba8Unorm,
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
                    // el.w6 == 1 means sampled image, 2 means storage image.
                    if el.w6 == 2 {
                        if el.w5 != 0 || dim == ViewDimension.Cube || dim == ViewDimension.CubeArray {
                            fail Invalid(misuse: Misuse.ShaderMismatch, at: el.word_pos)
                        }
                        sfmt := match SpvImageFormatToTextureFormat(el.w7) {
                            some(f) { f }
                            none { fail Invalid(misuse: Misuse.ShaderMismatch, at: el.word_pos) }
                        }
                        if has_refl {
                            try out_bindings.Push(
                                out_alloc.Must(),
                                SpvBinding(
                                    set: v.set,
                                    binding: v.binding,
                                    kind: SpvBindStorageTexture,
                                    read_only: v.non_writable,
                                    block_size: 0,
                                    dim,
                                    multisampled: false,
                                    sample_class: NumClassFloat,
                                    storage_format: sfmt,
                                    is_block_array: false,
                                    non_const_index: false,
                                ),
                            )
                        }
                    } else {
                        scls := SpvScalarClass(&scr, el.w1)
                        if has_refl {
                            try out_bindings.Push(
                                out_alloc.Must(),
                                SpvBinding(
                                    set: v.set,
                                    binding: v.binding,
                                    kind: SpvBindTexture,
                                    read_only: true,
                                    block_size: 0,
                                    dim,
                                    multisampled: el.w5 != 0,
                                    sample_class: scls,
                                    storage_format: TextureFormat.Rgba8Unorm,
                                    is_block_array: false,
                                    non_const_index: false,
                                ),
                            )
                        }
                    }
                } else if el.op == SpvOpTypeAccelerationStructure {
                    if !uses_ray_query {
                        fail Invalid(misuse: Misuse.BadShader, at: el.word_pos)
                    }
                    // A binding holds one top level; layouts have no arrays of them.
                    if is_arr {
                        fail Invalid(misuse: Misuse.ShaderMismatch, at: int(v.binding))
                    }
                    if has_refl {
                        try out_bindings.Push(
                            out_alloc.Must(),
                            SpvBinding(
                                set: v.set,
                                binding: v.binding,
                                kind: SpvBindTopLevel,
                                read_only: true,
                                ..zero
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
            blk_sz := try SpvTypeSize(b, &scr, sizes, elem_ty)
            if has_refl {
                try out_bindings.Push(out_alloc.Must(), SpvBinding(
                    set: v.set,
                    binding: v.binding,
                    kind: bind_kind,
                    read_only: v.non_writable,
                    block_size: blk_sz,
                    dim: ViewDimension.D2,
                    multisampled: false,
                    sample_class: NumClassFloat,
                    storage_format: TextureFormat.Rgba8Unorm,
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
            uses_num_workgroups,
            uses_ray_query,
            uses_inf_nan,
            uses_f16_arith,
            uses_f16_storage,
            uses_f16_uniform,
            subgroup_ops,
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

// Dummy fallback allocator never used when dynamic/has_refl is false (HeapList.New allocates nothing).
NullAllocFallback(): &Alloc {
    return mem.Null()
}

ValidateSpirvDynamic(
    scratch_alloc: &Alloc,
    b: []u8,
    stage: Stage,
    entry: str,
    out_alloc: ?&Alloc,
): Error!?SpirvReflection from out_alloc {
    bound := try SpvCheckHeader(b)
    var empty_types: [0]SpvTypeRec = []
    var empty_type_hash: [0]i32 = []
    var empty_vars: [0]SpvVarRec = []
    var empty_var_hash: [0]i32 = []
    var empty_decs: [0]SpvDecRec = []
    var empty_consts: [0]SpvConstRec = []
    var empty_const_hash: [0]i32 = []
    var empty_sizes: [0]int = []
    var scr := SpvScratch(
        dynamic: true,
        alloc: scratch_alloc,
        d_types: HeapList[SpvTypeRec].New(scratch_alloc),
        d_type_hash: HeapList[i32].New(scratch_alloc),
        d_vars: HeapList[SpvVarRec].New(scratch_alloc),
        d_var_hash: HeapList[i32].New(scratch_alloc),
        d_decs: HeapList[SpvDecRec].New(scratch_alloc),
        d_consts: HeapList[SpvConstRec].New(scratch_alloc),
        d_const_hash: HeapList[i32].New(scratch_alloc),
        f_types: mut empty_types[..],
        f_type_hash: mut empty_type_hash[..],
        f_vars: mut empty_vars[..],
        f_var_hash: mut empty_var_hash[..],
        f_decs: mut empty_decs[..],
        f_consts: mut empty_consts[..],
        f_const_hash: mut empty_const_hash[..],
        type_count: 0,
        var_count: 0,
        dec_count: 0,
        const_count: 0,
        decs_sorted: true,
    )
    defer scr.Free()
    return try ValidateSpirvCore(b, bound, stage, entry, mut scr, mut empty_sizes[..], out_alloc)
}

CheckSpirv(b: []u8, stage: Stage, entry: str): Error!void {
    bound := try SpvCheckHeader(b)
    var types_buf: [SpvFixedMaxTypes]SpvTypeRec = [Zero[SpvTypeRec](); SpvFixedMaxTypes]
    var type_hash_buf: [SpvFixedTypeHashCap]i32 = [-1; SpvFixedTypeHashCap]
    var vars_buf: [SpvFixedMaxGlobals]SpvVarRec = [Zero[SpvVarRec](); SpvFixedMaxGlobals]
    var var_hash_buf: [SpvFixedVarHashCap]i32 = [-1; SpvFixedVarHashCap]
    var decs_buf: [SpvFixedMaxDecorations]SpvDecRec = [Zero[SpvDecRec](); SpvFixedMaxDecorations]
    var consts_buf: [SpvFixedMaxIntConsts]SpvConstRec = [Zero[SpvConstRec](); SpvFixedMaxIntConsts]
    var const_hash_buf: [SpvFixedConstHashCap]i32 = [-1; SpvFixedConstHashCap]
    var sizes_buf: [SpvFixedMaxTypes]int = [-1; SpvFixedMaxTypes]
    nil_a := NullAllocFallback()
    var scr := SpvScratch(
        dynamic: false,
        alloc: nil_a,
        d_types: HeapList[SpvTypeRec].New(nil_a),
        d_type_hash: HeapList[i32].New(nil_a),
        d_vars: HeapList[SpvVarRec].New(nil_a),
        d_var_hash: HeapList[i32].New(nil_a),
        d_decs: HeapList[SpvDecRec].New(nil_a),
        d_consts: HeapList[SpvConstRec].New(nil_a),
        d_const_hash: HeapList[i32].New(nil_a),
        f_types: mut types_buf[..],
        f_type_hash: mut type_hash_buf[..],
        f_vars: mut vars_buf[..],
        f_var_hash: mut var_hash_buf[..],
        f_decs: mut decs_buf[..],
        f_consts: mut consts_buf[..],
        f_const_hash: mut const_hash_buf[..],
        type_count: 0,
        var_count: 0,
        dec_count: 0,
        const_count: 0,
        decs_sorted: true,
    )
    defer scr.Free()
    r_opt := try ValidateSpirvCore(b, bound, stage, entry, mut scr, mut sizes_buf[..], none)
    match r_opt {
        some(r) { r.Free(nil_a) }
        none {}
    }
}

CheckSpirvWith(a: &Arena, b: []u8, stage: Stage, entry: str): Error!void {
    _ = try SpvCheckHeader(b)
    var scratch := try a.Sub()
    defer scratch.Free()
    r_opt := try ValidateSpirvDynamic(scratch.Alloc(), b, stage, entry, none)
    match r_opt {
        some(r) { r.Free(NullAllocFallback()) }
        none {}
    }
}

ReflectSpirv(a: &Alloc, b: []u8, stage: Stage, entry: str): Error!SpirvReflection from a {
    r := try ValidateSpirvDynamic(a, b, stage, entry, some(a))
    return r.Must()
}
