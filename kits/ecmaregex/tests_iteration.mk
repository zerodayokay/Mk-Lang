// Why: result limits and VM budgets stop different kinds of work.
// What: check global iteration, capture ownership and allocation counts.
// How: compare complete matches to the existing single-search API, then
// vary only how many of a dense sequence the caller retains.

import std.mem
import std.text.wtf8

test "MatchIter index at the end of the integer range cannot advance" {
    units: [0]u16 = []
    last: int = 0x7FFF_FFFF_FFFF_FFFF
    for unicode in [true, false] {
        Assert(AdvanceStringIndex(&units, last - 1, unicode) == last)
        Assert(AdvanceStringIndex(&units, last, unicode) == last)
    }
}

test "MatchIter dense named capture storage" (sys: &System) {
    var text := Text.New(sys.arena)
    for _ in 0..4096 {
        try text.Push("x")
    }
    w := wtf8.Wtf8.FromStr(text.Done())
    re := try Compile(sys.arena, "(?<letter>x)", "g")
    counted := mem.Counting.New(sys.heap.Alloc())
    var a := try Arena.NewIn(counted.Alloc())
    defer a.Free()
    matches := try re.ExecAllWtf8(&a, w, DefaultStepBudget)
    Assert(matches.Len() == 4096 && matches[4095].Named("letter").Must().end == 4096)
    try sys.Print("named=4096 collected={bytes}\n", (bytes: counted.Peak()))
}

test "MatchIter uses one capture snapshot at a time and supports early stop" (sys: &System) {
    a := sys.arena
    re := try Compile(a, "(?<letter>x)", "g")
    units := try a.Slice[u16](4096)
    for i in 0..units.Len() {
        units[i] = 120
    }
    w := try wtf8.FromUtf16(a, units[..])
    for borrow in [true, false] {
        counted := mem.Counting.New(sys.heap.Alloc())
        var work := try Arena.NewIn(counted.Alloc())
        defer work.Free()
        var one := try Arena.NewIn(counted.Alloc())
        defer one.Free()
        var it := if borrow {
            try re.MatchesUtf16(&work, units[..], 0)
        } else {
            try re.MatchesWtf8(&work, w, 0)
        }
        first := (try it.Next(a)).Must()
        Assert(first.end == 1 && it.start == 1)
        var n := 1
        var after_first := 0
        for m := try it.Next(&one) {
            Assert(m.Named("letter").Must().start == n && m.end == n + 1)
            Assert(m.byte_start == n && m.byte_end == n + 1)
            if n == 1 {
                after_first = counted.Peak()
            }
            one.Reset()
            n += 1
        }
        Assert((try it.Next(&one)).IsNone())
        Assert(n == 4096 && counted.Peak() == after_first)
        Assert(first.Named("letter").Must().start == 0)
        try sys.Print(
            "borrow_units={borrow} matches={n} peak={peak}\n",
            (borrow, n, peak: counted.Peak()),
        )
    }
}

test "MatchIter exact and excess result counts include empty matches at EOF" (sys: &System) {
    a := sys.arena
    w := wtf8.Wtf8.FromStr("a😀")
    for flags in ["", "g", "gu", "gv", "gy", "guy"] {
        re := try Compile(a, "(?:)", flags)
        expected := if re.Flags().IsUnicode() { 3 } else { 4 }
        for n in -1..6 {
            limited := re.ExecAllWtf8Bounded(a, w, 8, n) else e {
                match e {
                    MatchLimitExceeded {
                        Assert(n < expected)
                        continue
                    }
                    _ { fail e }
                }
            }
            Assert(n >= expected && limited.Len() == expected)
            last := limited[expected - 1]
            Assert(last.start == 3 && last.end == 3 && last.byte_end == 5)
        }
    }
    missing := try Compile(a, "q", "g")
    Assert((try missing.ExecAllWtf8Bounded(a, w, 1, 0)).Len() == 0)
    sticky := try Compile(a, "a", "gy")
    Assert((try sticky.ExecAllWtf8Bounded(a, w, 8, 1)).Len() == 1)
}

test "MatchIter step exhaustion is distinct from the match limit" (sys: &System) {
    a := sys.arena
    w := wtf8.Wtf8.FromStr("abbbbbbbbbbbbb")
    re := try Compile(a, "a|(b+)+c", "g")
    var it := try re.MatchesWtf8(a, w, 16)
    Assert((try it.Next(a)).Must().end == 1)
    for _ in 0..2 {
        var stopped := false
        _ = it.Next(a) else e {
            stopped = match e {
                StepBudgetExceeded { true }
                _ { false }
            }
        }
        Assert(stopped && it.start == 1)
    }
    var exhausted := false
    _ = re.ExecAllWtf8Bounded(a, w, 16, 1) else e {
        exhausted = match e {
            StepBudgetExceeded { true }
            _ { false }
        }
    }
    Assert(exhausted)
}

CheckSnapshot(m: &Match, expected: &Match) {
    Assert(m.start == expected.start && m.end == expected.end)
    Assert(m.steps_used == expected.steps_used && m.next_index == expected.next_index)
    Assert(m.captures.Len() == expected.captures.Len() && m.groups.Len() == expected.groups.Len())
    for i in 0..m.captures.Len() {
        Assert(SameCapture(m.Group(i), expected.Group(i)))
    }
    for i in 0..m.groups.Len() {
        name := expected.groups[i].name
        Assert(m.groups[i].name == name)
        Assert(SameCapture(m.Named(name), expected.Named(name)))
    }
}

test "MatchIter all global Node cases agree with a fresh VM at each search" (sys: &System) {
    var work := try sys.arena.Sub()
    defer work.Free()
    var one := try sys.arena.Sub()
    defer one.Free()
    var cases := 0
    var count := 0
    for c in NodeCases {
        if !c.all || c.want == "syntax" {
            continue
        }
        cases += 1
        units := try HexUnits(&work, c.subject)
        pattern := try HexUnits(&work, c.pat)
        re := try CompileUnits(&work, pattern, c.flags)
        w := try wtf8.FromUtf16(&work, units)
        var bytes := try re.MatchesWtf8(&work, w, 0)
        var borrowed := try re.MatchesUtf16(&work, units, DefaultStepBudget)
        var idx := 0
        for m := try bytes.Next(&one) {
            expected := (try re.ExecUtf16(&one, units, idx)).Must()
            raw := (try borrowed.Next(&one)).Must()
            CheckSnapshot(&m, &expected)
            CheckSnapshot(&raw, &expected)
            Assert(m.byte_start == ReferenceByte(w.AsBytes(), expected.start))
            Assert(m.byte_end == ReferenceByte(w.AsBytes(), expected.end))
            Assert(raw.byte_start == expected.start && raw.byte_end == expected.end)
            idx = expected.next_index
            one.Reset()
            count += 1
        }
        Assert((try borrowed.Next(&one)).IsNone())
        Assert((try re.ExecUtf16(&one, units, idx)).IsNone())
        one.Reset()
        work.Reset()
    }
    Assert(cases > 0 && count > 0)
    try sys.Print("global patterns={cases} checked matches={count}\n", (cases, count))
}

test "MatchIter refusal while copying a capture leaves the same position" (sys: &System) {
    a := sys.arena
    var pattern := Text.New(a)
    for _ in 0..192 {
        try pattern.Push("(x)")
    }
    var text := Text.New(a)
    for _ in 0..384 {
        try text.Push("x")
    }
    w := wtf8.Wtf8.FromStr(text.Done())
    re := try Compile(a, pattern.Done(), "g")
    for persistent in [false, true] {
        var reached := false
        for at in 1..10 {
            var it := try re.MatchesWtf8(a, w, 0)
            first := (try it.Next(a)).Must()
            counted := mem.Counting.New(sys.heap.Alloc())
            failer := if persistent {
                mem.Failing.NewFrom(counted.Alloc(), at)
            } else {
                mem.Failing.New(counted.Alloc(), at)
            }
            var result := try Arena.NewIn(failer.Alloc())
            match it.Next(&result) {
                ok(m) {
                    Assert(m.Must().start == 192 && failer.Failed() == 0)
                    reached = true
                }
                err(e) {
                    match e {
                        OutOfMemory {}
                        _ { Assert(false) }
                    }
                    Assert(failer.Failed() > 0 && it.start == 192)
                    retry := it.Next(a).Must().Must()
                    Assert(retry.start == 192 && retry.byte_end == 384 && retry.Group(192).Must().start == 383)
                }
            }
            result.Free()
            Assert(counted.Live() == 0 && counted.Bytes() == 0)
            Assert(first.Group(192).Must().start == 191)
            if reached {
                Assert(at > 1)
                break
            }
        }
        Assert(reached)
    }
}

test "MatchIter work allocation failure retries the same Unicode search" (sys: &System) {
    a := sys.arena
    var text := Text.New(a)
    for _ in 0..192 {
        try text.Push("😀")
    }
    re := try Compile(a, "(?<unit>.)+", "gu")
    w := wtf8.Wtf8.FromStr(text.Done())
    for persistent in [false, true] {
        var reached := false
        for at in 1..48 {
            counted := mem.Counting.New(sys.heap.Alloc())
            f := if persistent {
                mem.Failing.NewFrom(counted.Alloc(), at)
            } else {
                mem.Failing.New(counted.Alloc(), at)
            }
            var work := try Arena.NewIn(f.Alloc())
            match re.MatchesWtf8(&work, w, 0) {
                err(OutOfMemory) { Assert(f.Failed() > 0) }
                ok(matches) {
                    var it := matches
                    match it.Next(a) {
                        ok(m) {
                            Assert(m.Must().Named("unit").Must().start == 382)
                            Assert(f.Failed() == 0 && m.Must().byte_end == 768)
                            reached = true
                        }
                        err(e) {
                            match e {
                                OutOfMemory {}
                                _ { Assert(false) }
                            }
                            Assert(f.Failed() > 0 && it.start == 0)
                            if !persistent {
                                retry := it.Next(a).Must().Must()
                                Assert(retry.byte_start == 0 && retry.byte_end == 768)
                                Assert(retry.Named("unit").Must().start == 382)
                            }
                        }
                    }
                }
            }
            work.Free()
            Assert(counted.Live() == 0 && counted.Bytes() == 0)
            if reached {
                Assert(at > 2)
                try sys.Print("VM refusals={n} persistent={persistent}\n", (n: at - 1, persistent))
                break
            }
        }
        Assert(reached)
    }
}
