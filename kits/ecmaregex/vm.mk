// Why: executes compiled RegExp bytecode with exact ECMA-262 RepeatMatcher,
// atomic lookahead/lookbehind, backreferences, ClassSet strings, and a hard
// backtracking step budget to avoid ReDoS hangs.
//
// What: VmExecUtf16, AdvanceStringIndex, and bytecode interpreter helpers.
//
// How: explicit Choice, CapUndo, and LoopUndo stacks allocated inside a caller
// arena so quantifier backtracking is iterative and bounded by steps_left.

import std.math
import std.simd

struct CapUndo {
    slot: int
    prev: Span
}

struct LoopFrame {
    count: int
    start_pos: int
}

struct LoopUndo {
    id: int
    prev: LoopFrame
}

struct Choice {
    pc: int
    pos: int
    cap_undo_len: int
    loop_undo_len: int
}

view struct VmState {
    caps: mut []Span
    cap_undo: List[CapUndo]
    loops: mut []LoopFrame
    loop_undo: List[LoopUndo]
    choices: List[Choice]
    cands: List[int]
    steps_left: int
    total_steps: int
}

/// AdvanceStringIndex moves one UTF-16 unit or, in Unicode mode, one
/// complete pair. At the largest int the next position saturates. O(1).
export AdvanceStringIndex(units: []u16, index: int, unicode_mode: bool): int {
    if index == 0x7FFF_FFFF_FFFF_FFFF {
        return index
    }
    if !unicode_mode || index < 0 || index + 1 >= units.Len() {
        return index + 1
    }
    first := units[index]
    if first < 0xD800 || first > 0xDBFF {
        return index + 1
    }
    second := units[index + 1]
    if second < 0xDC00 || second > 0xDFFF {
        return index + 1
    }
    return index + 2
}

/// VmExecUtf16 runs compiled prog against UTF-16 units starting at start_index
/// with at most budget VM steps before returning StepBudgetExceeded.
/// Under the u or v flag a start_index on the second unit of a surrogate pair
/// starts the search, and so the earliest match, at the pair's first unit.
export VmExecUtf16(
    a: &Arena,
    prog: &Prog,
    units: []u16,
    start_index: int,
    budget: int,
): Error!?Match from a {
    if start_index > units.Len() {
        return none
    }
    var state := try VmState.New(a, prog)
    start := try state.Search(prog, units, start_index, budget) else return none
    return some(try state.Result(a, prog, units, start))
}

// The four lists grow to the largest search so far. No returned match
// points into the VM, so the next search can reuse all of them.
VmState.New(a: &Arena, prog: &Prog): OutOfMemory!VmState from a {
    return VmState(
        caps: try a.Slice[Span](prog.cap_count + 1),
        cap_undo: List[CapUndo].New(a),
        loops: try a.Slice[LoopFrame](math.Max(1, prog.num_loops)),
        loop_undo: List[LoopUndo].New(a),
        choices: List[Choice].New(a),
        cands: List[int].New(a),
        steps_left: 0,
        total_steps: 0,
    )
}

VmState.Search(
    mut self,
    prog: &Prog,
    units: []u16,
    start_index: int,
    budget: int,
): Error!?int {
    self.steps_left = if budget <= 0 { DefaultStepBudget } else { budget }
    self.total_steps = 0
    var start := if start_index < 0 { 0 } else { start_index }
    if start > units.Len() {
        return none
    }
    // Under u and v the input is a list of code points, and the search
    // starts at the one the unit at start_index belongs to (ECMA-262
    // RegExpBuiltinExec, as V8 does): from the second unit of a pair, at
    // the pair's first unit, which is also the match's start.
    if prog.flags.IsUnicode() && start > 0 && start < units.Len() {
        if units[start] >= 0xDC00 && units[start] <= 0xDFFF && units[start - 1] >= 0xD800 && units[start - 1] <= 0xDBFF {
            start -= 1
        }
    }
    if prog.flags.sticky {
        ResetVmState(self)
        if try RunSubprogram(prog, units, 0, start, 0, self) {
            return some(start)
        }
        return none
    }
    for start <= units.Len() {
        if prog.first_unit >= 0 {
            if start >= units.Len() {
                break
            }
            off := simd.IndexUnit16(units[start..], Trunc[u16](prog.first_unit)) else break
            start += off
        }
        ResetVmState(self)
        if try RunSubprogram(prog, units, 0, start, 0, self) {
            return some(start)
        }
        if start == units.Len() {
            break
        }
        start = AdvanceStringIndex(units, start, prog.flags.IsUnicode())
    }
    return none
}

VmState.Result(
    &self,
    a: &Arena,
    prog: &Prog,
    units: []u16,
    match_start: int,
): OutOfMemory!Match from a {
    // Read full match end span (Slot 0 holds full match end in caps[0].end, set at Match).
    cap_len := self.caps.Len()
    match_end := self.caps[0].end
    out_caps := try a.Slice[Span](cap_len)
    out_caps[0] = Span(start: match_start, end: match_end, valid: true)
    for i in 1..cap_len {
        out_caps[i] = self.caps[i]
    }
    var out_groups := try List[NamedSpan].WithCapacity(a, prog.named_groups.Len())
    for gi in 0..prog.named_groups.Len() {
        ng := prog.named_groups[gi]
        var picked := Span(start: -1, end: -1, valid: false)
        for si in ng.slots_off..ng.slots_off + ng.slots_len {
            slot := prog.group_slots[si]
            if slot >= 1 && slot < cap_len && out_caps[slot].valid {
                picked = out_caps[slot]
                break
            }
        }
        dup_name := try a.Dup(ng.name)
        try out_groups.Push(NamedSpan(name: dup_name, span: picked))
    }
    next_idx := if match_end > match_start {
        match_end
    } else if prog.flags.global {
        AdvanceStringIndex(units, match_end, prog.flags.IsUnicode())
    } else {
        match_end
    }

    return Match(
        start: match_start,
        end: match_end,
        byte_start: match_start,
        byte_end: match_end,
        next_index: next_idx,
        steps_used: self.total_steps,
        captures: out_caps[..],
        groups: out_groups.Done()[..],
    )
}

ResetVmState(st: mut VmState) {
    for i in 0..st.caps.Len() {
        st.caps[i] = Span(start: -1, end: -1, valid: false)
    }
    for i in 0..st.loops.Len() {
        st.loops[i] = LoopFrame(count: 0, start_pos: -1)
    }
    st.cap_undo.Clear()
    st.loop_undo.Clear()
    st.choices.Clear()
}

RollbackState(st: mut VmState, cap_undo_len: int, loop_undo_len: int) {
    for st.cap_undo.Len() > cap_undo_len {
        if u := st.cap_undo.Pop() {
            st.caps[u.slot] = u.prev
        }
    }
    for st.loop_undo.Len() > loop_undo_len {
        if u := st.loop_undo.Pop() {
            st.loops[u.id] = u.prev
        }
    }
}

PushChoice(st: mut VmState, pc: int, pos: int): OutOfMemory!void {
    try st.choices.Push(Choice(
        pc,
        pos,
        cap_undo_len: st.cap_undo.Len(),
        loop_undo_len: st.loop_undo.Len(),
    ))
}

SaveCapSlot(st: mut VmState, slot: int, is_end: int, pos: int): OutOfMemory!void {
    if slot <= 0 || slot >= st.caps.Len() {
        return
    }
    prev := st.caps[slot]
    try st.cap_undo.Push(CapUndo(slot, prev))
    if is_end == 0 {
        if prev.end >= 0 && !prev.valid {
            st.caps[slot] = Span(start: pos, end: prev.end, valid: true)
        } else {
            st.caps[slot] = Span(start: pos, end: -1, valid: false)
        }
        return
    }
    if prev.start >= 0 && !prev.valid {
        st.caps[slot] = Span(start: prev.start, end: pos, valid: true)
    } else {
        st.caps[slot] = Span(start: -1, end: pos, valid: false)
    }
}

ResetCapSlots(st: mut VmState, start_slot: int, count: int): OutOfMemory!void {
    if count <= 0 || start_slot <= 0 {
        return
    }
    for k in 0..count {
        s := start_slot + k
        if s >= st.caps.Len() {
            break
        }
        if st.caps[s].valid || st.caps[s].start >= 0 || st.caps[s].end >= 0 {
            try st.cap_undo.Push(CapUndo(slot: s, prev: st.caps[s]))
            st.caps[s] = Span(start: -1, end: -1, valid: false)
        }
    }
}

UpdateLoopFrame(st: mut VmState, id: int, next: LoopFrame): OutOfMemory!void {
    try st.loop_undo.Push(LoopUndo(id, prev: st.loops[id]))
    st.loops[id] = next
}

RunSubprogram(
    prog: &Prog,
    units: []u16,
    init_pc: int,
    init_pos: int,
    choice_base: int,
    st: mut VmState,
): Error!bool {
    var pc := init_pc
    var pos := init_pos
    insts := prog.insts

    for {
        if st.steps_left <= 0 {
            fail StepBudgetExceeded
        }
        st.steps_left -= 1
        st.total_steps += 1

        ins := insts[pc]
        op := ins.op
        var fail_branch := false

        if op == Opcode.Match {
            if choice_base == 0 {
                st.caps[0].end = pos
            }
            return true
        } else if op == Opcode.Char {
            if !ins.f3 {
                if pos >= units.Len() {
                    fail_branch = true
                } else {
                    r := ReadScalarFwd(units, pos, ins.f2)
                    if Canonicalize(r.cp, ins.f1, ins.f2) == Canonicalize(ins.u, ins.f1, ins.f2) {
                        pos = r.next
                        pc += 1
                    } else {
                        fail_branch = true
                    }
                }
            } else {
                if pos <= 0 {
                    fail_branch = true
                } else {
                    r := ReadScalarRev(units, pos, ins.f2)
                    if Canonicalize(r.cp, ins.f1, ins.f2) == Canonicalize(ins.u, ins.f1, ins.f2) {
                        pos = r.prev
                        pc += 1
                    } else {
                        fail_branch = true
                    }
                }
            }
        } else if op == Opcode.Any {
            if !ins.f3 {
                if pos >= units.Len() {
                    fail_branch = true
                } else {
                    r := ReadScalarFwd(units, pos, ins.f2)
                    if !ins.f1 && IsLineTerminator(r.cp) {
                        fail_branch = true
                    } else {
                        pos = r.next
                        pc += 1
                    }
                }
            } else {
                if pos <= 0 {
                    fail_branch = true
                } else {
                    r := ReadScalarRev(units, pos, ins.f2)
                    if !ins.f1 && IsLineTerminator(r.cp) {
                        fail_branch = true
                    } else {
                        pos = r.prev
                        pc += 1
                    }
                }
            }
        } else if op == Opcode.Class {
            if !ins.f3 {
                if pos >= units.Len() {
                    fail_branch = true
                } else {
                    r := ReadScalarFwd(units, pos, ins.f2)
                    if EvalPred(prog.preds, prog.ranges, ins.a, r.cp) {
                        pos = r.next
                        pc += 1
                    } else {
                        fail_branch = true
                    }
                }
            } else {
                if pos <= 0 {
                    fail_branch = true
                } else {
                    r := ReadScalarRev(units, pos, ins.f2)
                    if EvalPred(prog.preds, prog.ranges, ins.a, r.cp) {
                        pos = r.prev
                        pc += 1
                    } else {
                        fail_branch = true
                    }
                }
            }
        } else if op == Opcode.StringClass {
            next_pos := try StepStringClass(prog, units, ins, pc + 1, pos, st)
            if next_pos < 0 {
                fail_branch = true
            } else {
                pos = next_pos
                pc += 1
            }
        } else if op == Opcode.Jmp {
            pc = ins.a
        } else if op == Opcode.Split {
            try PushChoice(st, ins.b, pos)
            pc = ins.a
        } else if op == Opcode.Save {
            try SaveCapSlot(st, ins.a, ins.b, pos)
            pc += 1
        } else if op == Opcode.ResetCaps {
            try ResetCapSlots(st, ins.a, ins.b)
            pc += 1
        } else if op == Opcode.Assert {
            if EvalAssert(ins, units, pos) {
                pc += 1
            } else {
                fail_branch = true
            }
        } else if op == Opcode.Backref {
            next_pos := EvalBackref(prog, ins, units, pos, st.caps[..])
            if next_pos < 0 {
                fail_branch = true
            } else {
                pos = next_pos
                pc += 1
            }
        } else if op == Opcode.LoopInit {
            try UpdateLoopFrame(st, ins.a, LoopFrame(count: 0, start_pos: -1))
            pc += 1
        } else if op == Opcode.LoopInc {
            cur_f := st.loops[ins.a]
            try UpdateLoopFrame(st, ins.a, LoopFrame(count: cur_f.count + 1, start_pos: pos))
            pc += 1
        } else if op == Opcode.LoopStep {
            f := st.loops[ins.a]
            min_r := ins.b
            max_r := ins.c
            if f.count > min_r && pos == f.start_pos {
                fail_branch = true
            } else if max_r >= 0 && f.count >= max_r {
                pc = ins.e
            } else if f.count < min_r {
                pc = ins.d
            } else if ins.f1 {
                try PushChoice(st, ins.e, pos)
                pc = ins.d
            } else {
                try PushChoice(st, ins.d, pos)
                pc = ins.e
            }
        } else if op == Opcode.Look {
            ok := try ExecLook(prog, units, ins, pos, st)
            if ok {
                pc += 1
            } else {
                fail_branch = true
            }
        }

        if fail_branch {
            if st.choices.Len() <= choice_base {
                return false
            }
            ch := st.choices.Pop().Must()
            RollbackState(st, ch.cap_undo_len, ch.loop_undo_len)
            pc = ch.pc
            pos = ch.pos
        }
    }
}

StepStringClass(
    prog: &Prog,
    units: []u16,
    ins: Inst,
    next_pc: int,
    pos: int,
    st: mut VmState,
): OutOfMemory!int {
    st.cands.Clear()
    if ins.f1 {
        try CollectStrMatchesAt(
            prog.str_preds,
            prog.str_spans,
            prog.str_units,
            ins.b,
            units,
            pos,
            ins.f2,
            ins.f3,
            mut st.cands,
        )
    }
    var char_ml := -1
    if !ins.f3 {
        if pos < units.Len() {
            r := ReadScalarFwd(units, pos, true)
            if EvalPred(prog.preds, prog.ranges, ins.a, r.cp) {
                char_ml = r.next - pos
            }
        }
    } else if pos > 0 {
        r := ReadScalarRev(units, pos, true)
        if EvalPred(prog.preds, prog.ranges, ins.a, r.cp) {
            char_ml = pos - r.prev
        }
    }
    if char_ml >= 0 {
        var dup := false
        for k in 0..st.cands.Len() {
            if st.cands[k] == char_ml {
                dup = true
                break
            }
        }
        if !dup {
            try st.cands.Push(char_ml)
            var i := st.cands.Len() - 1
            for i > 0 && st.cands[i] > st.cands[i - 1] {
                tmp := st.cands[i - 1]
                st.cands[i - 1] = st.cands[i]
                st.cands[i] = tmp
                i -= 1
            }
        }
    }
    if st.cands.Len() == 0 {
        return -1
    }
    var k := st.cands.Len() - 1
    for k >= 1 {
        ml := st.cands[k]
        alt_pos := if ins.f3 { pos - ml } else { pos + ml }
        try PushChoice(st, next_pc, alt_pos)
        k -= 1
    }
    best := st.cands[0]
    return if ins.f3 { pos - best } else { pos + best }
}

EvalAssert(ins: Inst, units: []u16, pos: int): bool {
    k := ins.a
    if k == AssertStart {
        if pos == 0 {
            return true
        }
        return ins.f1 && IsLineTerminator(u32(units[pos - 1]))
    }
    if k == AssertEnd {
        if pos == units.Len() {
            return true
        }
        return ins.f1 && IsLineTerminator(u32(units[pos]))
    }
    // AssertWordBound / AssertNotWordBound
    left_w := pos > 0 && IsWordChar(u32(units[pos - 1]), ins.f2)
    right_w := pos < units.Len() && IsWordChar(u32(units[pos]), ins.f2)
    is_bound := left_w != right_w
    if k == AssertWordBound {
        return is_bound
    }
    return !is_bound
}

EvalBackref(prog: &Prog, ins: Inst, units: []u16, pos: int, caps: []Span): int {
    var found := false
    var sp := Span(start: -1, end: -1, valid: false)
    for idx in ins.a..ins.a + ins.b {
        slot := prog.group_slots[idx]
        if slot >= 1 && slot < caps.Len() && caps[slot].valid {
            sp = caps[slot]
            found = true
            break
        }
    }
    if !found {
        return pos
    }
    pat := units[sp.start..sp.end]
    plen := pat.Len()
    if plen == 0 {
        return pos
    }
    if !ins.f3 {
        if pos + plen > units.Len() {
            return -1
        }
        if UnitsEqualFold(pat, units[pos..pos + plen], ins.f1, ins.f2) {
            return pos + plen
        }
        return -1
    }
    if pos < plen {
        return -1
    }
    if UnitsEqualFold(pat, units[pos - plen..pos], ins.f1, ins.f2) {
        return pos - plen
    }
    return -1
}

ExecLook(prog: &Prog, units: []u16, ins: Inst, pos: int, st: mut VmState): Error!bool {
    saved_choices := st.choices.Len()
    saved_cap_undo := st.cap_undo.Len()
    saved_loop_undo := st.loop_undo.Len()

    matched := try RunSubprogram(prog, units, ins.a, pos, saved_choices, st)
    st.choices.Truncate(saved_choices)
    // Always restore inner loop frame mutations from the lookaround subprogram.
    for st.loop_undo.Len() > saved_loop_undo {
        if u := st.loop_undo.Pop() {
            st.loops[u.id] = u.prev
        }
    }

    if ins.f1 {
        // Positive lookaround keeps captures on success, rolls back on failure.
        if !matched {
            RollbackState(st, saved_cap_undo, saved_loop_undo)
        }
        return matched
    }
    // Negative lookaround always clears any provisional captures from inside the body.
    RollbackState(st, saved_cap_undo, saved_loop_undo)
    return !matched
}
