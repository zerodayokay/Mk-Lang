// Why: compiling the RegExp AST into flat linear bytecode separates syntax/IR
// from execution, supports reversed right-to-left subprograms for lookbehinds,
// and computes SIMD first-unit prefilters when safe.
//
// What: Opcode, Inst, Prog, and CompileAst.
//
// How: recursive AST lowering over Ast nodes, emitting jump-patched instructions,
// dedicated LoopInit/LoopStep/LoopInc opcodes, and standalone subprograms for Look.

/// Opcode identifies one bytecode VM instruction.
export enum Opcode {
    Match
    Char
    Any
    Class
    StringClass
    Jmp
    Split
    Save
    ResetCaps
    Assert
    Backref
    LoopInit
    LoopStep
    LoopInc
    Look
}

/// Inst is a single VM bytecode instruction.
export struct Inst {
    export op: Opcode
    export a: int
    export b: int
    export c: int
    export d: int
    export e: int
    export u: u32
    export f1: bool
    export f2: bool
    export f3: bool
}

/// Prog holds compiled VM bytecode and immutable AST predicate/capture metadata.
export view struct Prog {
    export flags: Flags
    export cap_count: int
    export num_loops: int
    export first_unit: i32
    export insts: []Inst
    export preds: []CharPred
    export ranges: []Range
    export str_preds: []StrPred
    export str_spans: []StrSpan
    export str_units: []u16
    export group_slots: []int
    export named_groups: []NamedGroupSlot
}

view struct Comp {
    ast: &Ast
    insts: List[Inst]
    num_loops: int
    rev: bool
}

MakeInst(op: Opcode): Inst {
    return Inst(op, ..zero)
}

/// CompileAst lowers a parsed Ast into an executable Prog.
export CompileAst(a: &Arena, ast: &Ast): OutOfMemory!Prog from a {
    var comp := Comp(
        ast,
        insts: List[Inst].New(a),
        ..zero
    )
    if ast.root >= 0 {
        try comp.EmitNode(ast.root)
    }
    _ = try comp.EmitOp(Opcode.Match)

    // Extract single required ASCII/BMP literal leading unit for SIMD unanchored prefiltering.
    first := ExtractFirstUnit(ast, ast.root)

    insts_sl := try a.Slice[Inst](comp.insts.Len())
    insts_sl.CopyFrom(comp.insts.Items())
    preds := try a.Slice[CharPred](ast.preds.Len())
    preds.CopyFrom(ast.preds.Items())
    ranges := try a.Slice[Range](ast.ranges.Len())
    ranges.CopyFrom(ast.ranges.Items())
    spreds := try a.Slice[StrPred](ast.str_preds.Len())
    spreds.CopyFrom(ast.str_preds.Items())
    sspans := try a.Slice[StrSpan](ast.str_spans.Len())
    sspans.CopyFrom(ast.str_spans.Items())
    sunits := try a.Slice[u16](ast.str_units.Len())
    sunits.CopyFrom(ast.str_units.Items())
    gslots := try a.Slice[int](ast.group_slots.Len())
    gslots.CopyFrom(ast.group_slots.Items())
    var ngroups := List[NamedGroupSlot].New(a)
    for ng in ast.named_groups {
        dup_name := try a.Dup(ng.name)
        try ngroups.Push(NamedGroupSlot(
            name: dup_name,
            slots_off: ng.slots_off,
            slots_len: ng.slots_len,
        ))
    }

    return Prog(
        flags: ast.flags,
        cap_count: ast.cap_count,
        num_loops: comp.num_loops,
        first_unit: first,
        insts: insts_sl[..],
        preds: preds[..],
        ranges: ranges[..],
        str_preds: spreds[..],
        str_spans: sspans[..],
        str_units: sunits[..],
        group_slots: gslots[..],
        named_groups: ngroups.Done()[..],
    )
}

Comp.PushInst(mut self, ins: Inst): OutOfMemory!int {
    pc := self.insts.Len()
    try self.insts.Push(ins)
    return pc
}

Comp.EmitOp(mut self, op: Opcode): OutOfMemory!int {
    return try self.PushInst(MakeInst(op))
}

Comp.EmitNode(mut self, id: int): OutOfMemory!void {
    nd := self.ast.nodes[id]
    k := nd.kind
    if k == NodeKind.Empty {
        return
    }
    if k == NodeKind.Lit {
        var ins := MakeInst(Opcode.Char)
        ins.u = nd.u
        ins.f1 = nd.flag
        ins.f2 = nd.flag2
        ins.f3 = self.rev
        _ = try self.PushInst(ins)
        return
    }
    if k == NodeKind.Any {
        var ins := MakeInst(Opcode.Any)
        ins.f1 = nd.flag
        ins.f2 = self.ast.flags.IsUnicode()
        ins.f3 = self.rev
        _ = try self.PushInst(ins)
        return
    }
    if k == NodeKind.CharClass {
        var ins := MakeInst(Opcode.Class)
        ins.a = nd.a
        ins.f2 = self.ast.flags.IsUnicode()
        ins.f3 = self.rev
        _ = try self.PushInst(ins)
        return
    }
    if k == NodeKind.StringClass {
        var ins := MakeInst(Opcode.StringClass)
        ins.a = nd.a
        ins.b = nd.b
        ins.f1 = nd.flag
        ins.f2 = nd.flag2
        ins.f3 = self.rev
        _ = try self.PushInst(ins)
        return
    }
    if k == NodeKind.Assert {
        var ins := MakeInst(Opcode.Assert)
        ins.a = nd.a
        ins.f1 = nd.flag
        ins.f2 = nd.flag2
        _ = try self.PushInst(ins)
        return
    }
    if k == NodeKind.Backref {
        var ins := MakeInst(Opcode.Backref)
        ins.a = nd.a
        ins.b = nd.b
        ins.f1 = nd.flag
        ins.f2 = nd.flag2
        ins.f3 = self.rev
        _ = try self.PushInst(ins)
        return
    }
    if k == NodeKind.Cap {
        var open_ins := MakeInst(Opcode.Save)
        open_ins.a = nd.b
        open_ins.b = if self.rev { 1 } else { 0 }
        _ = try self.PushInst(open_ins)
        try self.EmitNode(nd.a)
        var close_ins := MakeInst(Opcode.Save)
        close_ins.a = nd.b
        close_ins.b = if self.rev { 0 } else { 1 }
        _ = try self.PushInst(close_ins)
        return
    }
    if k == NodeKind.Cat {
        if self.rev {
            var j := nd.a + nd.b - 1
            for j >= nd.a {
                try self.EmitNode(self.ast.kids[j])
                j -= 1
            }
            return
        }
        for j in nd.a..nd.a + nd.b {
            try self.EmitNode(self.ast.kids[j])
        }
        return
    }
    if k == NodeKind.Alt {
        try self.EmitAlt(nd.a, nd.b)
        return
    }
    if k == NodeKind.Quant {
        try self.EmitQuant(nd)
        return
    }
    // NodeKind.Look
    try self.EmitLook(nd)
}

Comp.EmitAlt(mut self, off: int, count: int): OutOfMemory!void {
    if count <= 0 {
        return
    }
    if count == 1 {
        try self.EmitNode(self.ast.kids[off])
        return
    }
    // Emit chained Splits ending in a list of Jmps that patch to join_pc.
    a := self.ast.arena
    var jmps := List[int].New(a)
    for idx in 0..count - 1 {
        sp_pc := try self.EmitOp(Opcode.Split)
        branch_pc := self.insts.Len()
        try self.EmitNode(self.ast.kids[off + idx])
        j_pc := try self.EmitOp(Opcode.Jmp)
        try jmps.Push(j_pc)
        next_pc := self.insts.Len()
        self.insts[sp_pc].a = branch_pc
        self.insts[sp_pc].b = next_pc
    }
    try self.EmitNode(self.ast.kids[off + count - 1])
    end_pc := self.insts.Len()
    for j in 0..jmps.Len() {
        self.insts[jmps[j]].a = end_pc
    }
}

Comp.EmitQuant(mut self, nd: AstNode): OutOfMemory!void {
    loop_id := self.num_loops
    self.num_loops += 1

    var init_ins := MakeInst(Opcode.LoopInit)
    init_ins.a = loop_id
    _ = try self.PushInst(init_ins)

    step_pc := try self.EmitOp(Opcode.LoopStep)
    body_enter_pc := self.insts.Len()

    var inc_ins := MakeInst(Opcode.LoopInc)
    inc_ins.a = loop_id
    _ = try self.PushInst(inc_ins)

    if nd.u > 0 {
        var rst := MakeInst(Opcode.ResetCaps)
        rst.a = nd.d
        rst.b = Cast[int](nd.u)
        _ = try self.PushInst(rst)
    }

    try self.EmitNode(nd.a)
    var back := MakeInst(Opcode.Jmp)
    back.a = step_pc
    _ = try self.PushInst(back)

    exit_pc := self.insts.Len()
    var step := MakeInst(Opcode.LoopStep)
    step.a = loop_id
    step.b = nd.b
    step.c = nd.c
    step.d = body_enter_pc
    step.e = exit_pc
    step.f1 = nd.flag // greedy
    self.insts[step_pc] = step
}

Comp.EmitLook(mut self, nd: AstNode): OutOfMemory!void {
    // Emit Jmp past inline subprogram so main execution flows seamlessly around it.
    skip_pc := try self.EmitOp(Opcode.Jmp)
    sub_pc := self.insts.Len()

    prev_rev := self.rev
    self.rev = nd.flag2
    try self.EmitNode(nd.a)
    self.rev = prev_rev
    _ = try self.EmitOp(Opcode.Match)

    after_sub := self.insts.Len()
    self.insts[skip_pc].a = after_sub

    var lk := MakeInst(Opcode.Look)
    lk.a = sub_pc
    lk.b = nd.b
    lk.c = nd.c
    lk.f1 = nd.flag  // positive
    lk.f2 = nd.flag2 // lookbehind (rev)
    _ = try self.PushInst(lk)
}

// ExtractFirstUnit returns a mandatory first UTF-16 code unit (>= 0) when safe for SIMD prefiltering.
ExtractFirstUnit(ast: &Ast, id: int): i32 {
    if id < 0 || ast.flags.sticky || ast.flags.ignore_case {
        return -1
    }
    nd := ast.nodes[id]
    if nd.kind == NodeKind.Lit {
        if !nd.flag && nd.u < 0xD800 {
            return Trunc[i32](nd.u)
        }
        return -1
    }
    if nd.kind == NodeKind.Cap {
        return ExtractFirstUnit(ast, nd.a)
    }
    if nd.kind == NodeKind.Cat && nd.b > 0 {
        return ExtractFirstUnit(ast, ast.kids[nd.a])
    }
    if nd.kind == NodeKind.Quant && nd.b >= 1 {
        return ExtractFirstUnit(ast, nd.a)
    }
    return -1
}
