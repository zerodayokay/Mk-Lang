// Why: a scanner usually needs one match or a limited result list. A
// step budget bounds one VM search, not the number of returned matches.
//
// What: MatchIter over borrowed UTF-16 or WTF-8, and a bounded collector.
//
// How: reuse the VM between searches and publish a fresh capture snapshot
// only after the search succeeds. No offset advances on a failed copy.

import std.text.wtf8

/// A collection would contain more than the caller's match limit.
/// A negative limit also fails, before preparing the input.
export error MatchLimitExceeded

/// A forward sequence of non-overlapping matches. It borrows the pattern,
/// input and work arena. Drop the iterator to stop without searching again.
export view struct MatchIter {
    prog: &Prog
    units: []u16
    offsets: ?Wtf8Offsets
    state: VmState
    budget: int
    start: int
    done: bool
}

/// Search borrowed UTF-16 units with no input copy. Construction reserves
/// storage for the pattern's captures and loops in work. Each search gets
/// budget_per_match steps, or DefaultStepBudget for a nonpositive budget.
export RegExp.MatchesUtf16(
    &self,
    work: &Arena,
    units: []u16,
    budget_per_match: int,
): OutOfMemory!MatchIter from self, work, units {
    return MatchIter(
        prog: &self.prog,
        units,
        offsets: none,
        state: try VmState.New(work, &self.prog),
        budget: budget_per_match,
        ..zero
    )
}

/// Decode input once into work, retaining the WTF-8 bytes for a forward
/// scan of match offsets. Takes linear work and space in the input plus
/// the pattern storage of MatchesUtf16.
export RegExp.MatchesWtf8(
    &self,
    work: &Arena,
    input: wtf8.Wtf8,
    budget_per_match: int,
): OutOfMemory!MatchIter from self, work, input {
    units := try wtf8.ToUtf16(work, input)
    var it := try self.MatchesUtf16(work, units, budget_per_match)
    it.offsets = some(Wtf8Offsets(bytes: input.AsBytes(), ..zero))
    return it
}

MatchIter.Search(mut self): Error!?int {
    if self.done {
        return none
    }
    start := try self.state.Search(self.prog, self.units, self.start, self.budget)
    self.done = start.IsNone()
    return start
}

/// Return an independent snapshot of the next match in a. Reuse the work
/// arena across searches. Reset a only after the last use of that match.
/// The step budget starts fresh at each search. A failure leaves the
/// position unchanged but can leave partial allocations in either arena.
/// Each result costs space for its captures and named groups.
export MatchIter.Next(mut self, a: &Arena): Error!?Match from a {
    start := try self.Search() else return none
    var result := try self.state.Result(a, self.prog, self.units, start)
    if offsets := mut self.offsets {
        result.byte_start = offsets.Advance(result.start)
        result.byte_end = offsets.Advance(result.end)
    }
    self.start = if result.end > start {
        result.end
    } else {
        AdvanceStringIndex(self.units, result.end, self.prog.flags.IsUnicode())
    }
    return some(result)
}

/// Like ExecAllWtf8, but retain at most max_matches matches. After that
/// many, search once without copying captures to distinguish an exact fit
/// from MatchLimitExceeded. A failure leaves any prior allocations in a.
/// Work is at most max_matches successful searches plus one final search.
export RegExp.ExecAllWtf8Bounded(
    &self,
    a: &Arena,
    input: wtf8.Wtf8,
    budget_per_match: int,
    max_matches: int,
): Error|MatchLimitExceeded![]Match from a {
    if max_matches < 0 {
        fail MatchLimitExceeded
    }
    var it := try self.MatchesWtf8(a, input, budget_per_match)
    var out := List[Match].New(a)
    for out.Len() < max_matches {
        m := try it.Next(a) else return out.Done()[..]
        try out.Push(m)
    }
    if (try it.Search()).IsSome() {
        fail MatchLimitExceeded
    }
    return out.Done()[..]
}
