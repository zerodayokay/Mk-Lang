// Why: callers need a clean, ergonomic RegExp facade compiling ECMA-262 patterns
// and matching over both WTF-8 strings (std.text.wtf8) and UTF-16 code-unit slices.
//
// What: RegExp, Compile, CompileWtf8, CompileUnits, Exec*, ExecAllWtf8, Test*,
// Flags, and CaptureCount.
//
// How: lowers patterns via ParsePattern + CompileAst, runs VmExecUtf16 with a
// caller-configurable backtracking step budget, and maps UTF-16 spans onto WTF-8 bytes.

import std.text.wtf8

/// RegExp is a compiled ECMA-262 regular expression ready for repeated matching.
export view struct RegExp {
    prog: Prog
}

/// Compile parses and compiles a UTF-8 pattern string and ECMA-262 flags ("dgimsuvy").
export Compile(a: &Arena, pattern: str, flags: str): Error!RegExp from a {
    return try CompileWtf8(a, wtf8.Wtf8.FromStr(pattern), flags)
}

/// CompileWtf8 parses and compiles a WTF-8 pattern (which may contain unpaired surrogates)
/// and ECMA-262 flags ("dgimsuvy").
export CompileWtf8(a: &Arena, pattern: wtf8.Wtf8, flags: str): Error!RegExp from a {
    units := try wtf8.ToUtf16(a, pattern)
    return try CompileUnits(a, units, flags)
}

/// CompileUnits parses and compiles raw UTF-16 pattern code units and flags ("dgimsuvy").
export CompileUnits(a: &Arena, pattern: []u16, flags: str): Error!RegExp from a {
    f := try ParseFlags(flags)
    ast := try ParsePattern(a, pattern, f)
    prog := try CompileAst(a, &ast)
    return RegExp(prog)
}

/// Flags returns the parsed Flags active on this compiled RegExp.
export RegExp.Flags(&self): Flags {
    return self.prog.flags
}

/// CaptureCount returns the number of numbered capturing groups (excluding group 0).
export RegExp.CaptureCount(&self): int {
    return self.prog.cap_count
}

/// ExecUtf16 matches against UTF-16 code units from start_index using DefaultStepBudget.
/// Under the u or v flag a start_index on the second unit of a surrogate pair
/// starts the search, and so the earliest match, at the pair's first unit.
export RegExp.ExecUtf16(&self, a: &Arena, units: []u16, start_index: int): Error!?Match from a {
    return try self.ExecUtf16WithBudget(a, units, start_index, DefaultStepBudget)
}

/// ExecUtf16WithBudget matches against UTF-16 code units from start_index with a hard step budget.
/// Under the u or v flag a start_index on the second unit of a surrogate pair
/// starts the search, and so the earliest match, at the pair's first unit.
export RegExp.ExecUtf16WithBudget(
    &self,
    a: &Arena,
    units: []u16,
    start_index: int,
    budget: int,
): Error!?Match from a {
    return try VmExecUtf16(a, &self.prog, units, start_index, budget)
}

/// ExecWtf8 matches against a WTF-8 string from UTF-16 code unit index start_index.
/// Under the u or v flag a start_index on the second unit of a surrogate pair
/// starts the search, and so the earliest match, at the pair's first unit.
export RegExp.ExecWtf8(&self, a: &Arena, input: wtf8.Wtf8, start_index: int): Error!?Match from a {
    return try self.ExecWtf8WithBudget(a, input, start_index, DefaultStepBudget)
}

/// ExecWtf8WithBudget matches against a WTF-8 string from UTF-16 code unit start_index
/// using budget backtracking steps, filling byte_start and byte_end in WTF-8 bytes.
/// Under the u or v flag a start_index on the second unit of a surrogate pair
/// starts the search, and so the earliest match, at the pair's first unit.
export RegExp.ExecWtf8WithBudget(
    &self,
    a: &Arena,
    input: wtf8.Wtf8,
    start_index: int,
    budget: int,
): Error!?Match from a {
    units := try wtf8.ToUtf16(a, input)
    if var out := try VmExecUtf16(a, &self.prog, units, start_index, budget) {
        var offsets := Wtf8Offsets(bytes: input.AsBytes(), ..zero)
        out.byte_start = offsets.Advance(out.start)
        out.byte_end = offsets.Advance(out.end)
        return some(out)
    }
    return none
}

/// Exec matches against a UTF-8 str starting at UTF-16 code unit index start_index.
/// Under the u or v flag a start_index on the second unit of a surrogate pair
/// starts the search, and so the earliest match, at the pair's first unit.
export RegExp.Exec(&self, a: &Arena, input: str, start_index: int): Error!?Match from a {
    return try self.ExecWtf8(a, wtf8.Wtf8.FromStr(input), start_index)
}

/// ExecWithBudget matches against a UTF-8 str from UTF-16 code unit index start_index
/// with a backtracking step budget.
/// Under the u or v flag a start_index on the second unit of a surrogate pair
/// starts the search, and so the earliest match, at the pair's first unit.
export RegExp.ExecWithBudget(
    &self,
    a: &Arena,
    input: str,
    start_index: int,
    budget: int,
): Error!?Match from a {
    return try self.ExecWtf8WithBudget(a, wtf8.Wtf8.FromStr(input), start_index, budget)
}

/// TestUtf16 reports whether units match starting at or after start_index, or
/// under the u or v flag at the pair's first unit when start_index is on the
/// second unit of a surrogate pair.
export RegExp.TestUtf16(&self, a: &Arena, units: []u16, start_index: int): Error!bool {
    m := try self.ExecUtf16WithBudget(a, units, start_index, DefaultStepBudget)
    return m.IsSome()
}

/// TestWtf8 reports whether input matches starting at or after UTF-16 unit
/// start_index, or under the u or v flag at the pair's first unit when
/// start_index is on the second unit of a surrogate pair.
export RegExp.TestWtf8(&self, a: &Arena, input: wtf8.Wtf8, start_index: int): Error!bool {
    m := try self.ExecWtf8WithBudget(a, input, start_index, DefaultStepBudget)
    return m.IsSome()
}

/// Test reports whether UTF-8 input matches this RegExp.
export RegExp.Test(&self, a: &Arena, input: str): Error!bool {
    return try self.TestWtf8(a, wtf8.Wtf8.FromStr(input), 0)
}

/// ExecAllWtf8 collects all non-overlapping global matches in input, advancing empty matches
/// per ECMA-262 AdvanceStringIndex (handling surrogate pairs cleanly under u/v).
/// Fails with StepBudgetExceeded if a search exhausts budget_per_match or OutOfMemory
/// if a cannot hold the UTF-16 units, VM state or results. Mapping the match endpoints
/// to bytes takes one forward scan with constant extra space across all matches.
export RegExp.ExecAllWtf8(
    &self,
    a: &Arena,
    input: wtf8.Wtf8,
    budget_per_match: int,
): Error![]Match from a {
    units := try wtf8.ToUtf16(a, input)
    var offsets := Wtf8Offsets(bytes: input.AsBytes(), ..zero)
    var out := List[Match].New(a)
    var idx := 0
    for idx <= units.Len() {
        var fixed := (try VmExecUtf16(a, &self.prog, units, idx, budget_per_match)) else break
        fixed.byte_start = offsets.Advance(fixed.start)
        fixed.byte_end = offsets.Advance(fixed.end)
        try out.Push(fixed)
        if fixed.end > fixed.start {
            idx = fixed.end
        } else {
            idx = AdvanceStringIndex(units, fixed.end, self.prog.flags.IsUnicode())
        }
    }
    return out.Done()[..]
}

// Full match endpoints arrive in nondecreasing order. Captures in lookarounds
// can lie outside the match and keep their UTF-16 spans.
view struct Wtf8Offsets {
    bytes: []u8
    at: int
    units: int
}

// at and units describe the same prefix. A target inside a pair rounds up
// to its end, so the split and the next unit boundary share a byte offset.
nosuspend noalloc Wtf8Offsets.Advance(mut self, target: int): int {
    for self.units < target && self.at < self.bytes.Len() {
        lead := self.bytes[self.at]
        self.units += 1
        if lead < 0x80 {
            self.at += 1
        } else if lead < 0xE0 {
            self.at += 2
        } else if lead < 0xF0 {
            self.at += 3
        } else {
            self.at += 4
            self.units += 1
        }
    }
    return self.at
}
