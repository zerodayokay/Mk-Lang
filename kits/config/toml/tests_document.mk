// Why: the interpretation of a key depends on table scope and spelling.
// A failed read or allocation must leave earlier documents usable.
//
// What: Config TOML tests for values, path conflicts and resource bounds.
//
// How: check a typed document and its positions, enumerate single and
// persistent backing refusals and replay both valid and invalid inputs.

import std.mem
import std.testing

Rejected(source: str, limits: Limits, a: &Arena): (problem: Problem, line: int, column: int) {
    _ = Parse(a, source, limits) else e {
        match e {
            Invalid(problem, line, column, offset) {
                p := Position.After(source.AsBytes()[..offset])
                Assert(line == p.line && column == p.column)
                return (problem, line, column)
            }
            OutOfMemory { Assert(false) }
        }
        return (problem: Problem.Syntax, line: 0, column: 0)
    }
    Assert(false)
    return (problem: Problem.Syntax, line: 0, column: 0)
}

test "Config TOML nested headers and arrays follow the current element" (sys: &System) {
    var input := try Arena.New(sys.heap)
    defer input.Free()
    s := try input.Dup("""
        [site.options]
        names = ["a", 'b', # kept
                 "c",]
        [site]
        name = "Québec"
        "a.b" = { left = 0b110, right = 0xFF }
        [[site.jobs]]
        id = 1
        [site.jobs.extra]
        rate = 1_2.5e-2
        [[site.jobs]]
        id = 2
        [site.jobs.extra]
        active = true
        """)
    root := try Parse(sys.arena, s, Limits.Default())
    input.Reset()
    site := root.Get("site").Must()
    Assert(site.Len() == 4 && site.Get("name").Must().String().Must() == "Québec")
    Assert(site.Get("a.b").Must().Get("right").Must().Integer().Must() == 255)
    Assert(site.Get("a.b").Must().Get("left").Must().Integer().Must() == 6)
    Assert(site.Get("a.b").Must().Get("left").Must().Float().IsNone())
    Assert(site.Get("options").Must().Get("names").Must().Len() == 3)
    jobs := site.Get("jobs").Must()
    Assert(jobs.Kind() == Kind.Array && jobs.Len() == 2 && jobs.Get("").IsNone())
    var it := jobs.Children()
    first := it.Next().Must()
    second := it.Next().Must()
    Assert(it.Next().IsNone() && it.Next().IsNone())
    Assert(first.Get("id").Must().Integer().Must() == 1)
    Assert(first.Get("extra").Must().Get("rate").Must().Float().Must() == 0.125)
    Assert(second.Get("id").Must().Integer().Must() == 2)
    Assert(second.Get("extra").Must().Get("active").Must().Boolean().Must())
}

test "Config TOML multiline strings escapes integers and time spellings" (sys: &System) {
    a := sys.arena
    lim := Limits.Default()
    src := "key = \"\"\"\r\none\\ \r\n  two\\u0020\\U0001F642\"\"\"\nraw='''\n\\n'''"
    doc := try Parse(a, src, lim)
    Assert(doc.Get("key").Must().String().Must() == "onetwo 🙂")
    Assert(doc.Get("raw").Must().String().Must() == "\\n")
    numbers := try Parse(a, "i=-9_223_372_036_854_775_808\no=0o75\nf=123e-2\ng=-inf\n", lim)
    Assert(numbers.Get("i").Must().Integer().Must() == -9_223_372_036_854_775_807 - 1)
    Assert(numbers.Get("o").Must().Integer().Must() == 61)
    Assert(numbers.Get("f").Must().Float().Must() == 1.23)
    Assert(numbers.Get("g").Must().Float().Must().Bits() == 0xFFF0000000000000)
    dates := try Parse(a, "d=2000-02-29\nt=23:59:59.4567\nx=1999-12-31 23:59:59-08:00", lim)
    Assert(dates.Get("d").Must().Kind() == Kind.LocalDate)
    Assert(dates.Get("t").Must().Kind() == Kind.LocalTime)
    Assert(dates.Get("x").Must().Kind() == Kind.OffsetDateTime)
    Assert(dates.Get("x").Must().DateTime().Must() == "1999-12-31 23:59:59-08:00")
}

test "Config TOML refuses duplicates syntax errors and ambiguous paths" (sys: &System) {
    a := sys.arena
    lim := Limits.Default()
    err := Rejected("a=1\r\n   \"\\u0061\"=2", lim, a)
    Assert(err.problem == Problem.Duplicate && err.line == 2 && err.column == 4)
    for bad in [
        "[x]\n[x]", "a.b = 5\n[a]", "a={}\na.b=0", "a=[]\n[[a]]", "a=1\n[a.b]",
        "x={a=2,}", "x={\na=2}", "x=[1 2]", "x=01", "x=-0xFF", "x=1__2",
        "x=2_", "x=1.e3", "x=9223372036854775808", "x=0x8000000000000000",
        "x=-9223372036854775809", "x=\"\\uD800\"", "x=\"\\U00110000\"", "x=0x_1",
        "x=2023-02-29", "x=01:59:60", "x=2024-01-01T12:00:00+24:00",
        "x=12:00:00Z", "x='raw\r'", "x = 4 #\u{7F}", "x=\"bad\\x20\"",
    ] {
        _ = Rejected(bad, lim, a)
    }
}

test "Config TOML enforces input node and depth limits inclusively" (sys: &System) {
    a := sys.arena
    input := "a.b=[1,2]"
    var lim := Limits(bytes: input.Len(), nodes: 4, depth: 3)
    Assert((try Parse(a, input, lim)).Len() == 1)
    lim.bytes -= 1
    Assert(Rejected(input, lim, a).problem == Problem.TooLarge)
    lim.bytes += 1
    lim.nodes = 3
    Assert(Rejected(input, lim, a).problem == Problem.TooMany)
    lim.nodes = 4
    lim.depth = 2
    Assert(Rejected(input, lim, a).problem == Problem.TooDeep)
    lim.depth = 65
    Assert(Rejected(input, lim, a).problem == Problem.BadLimits)
    lim = Limits.Default()
    lim.depth = 64
    var nested := Text.New(a)
    try nested.Push("k=")
    for _ in 0..63 { try nested.Push("[") }
    try nested.Push("1")
    for _ in 0..63 { try nested.Push("]") }
    Assert((try Parse(a, nested.Done(), lim)).Len() == 1)
}

test "Config TOML backing allocation refusal and retry" (sys: &System) {
    var t := Text.New(sys.arena)
    for i in 0..100 {
        try t.Push(try sys.arena.Fmt("key{n}.items=['entry', 2, true]\n", (n: i)))
    }
    input := t.Done()
    for persistent in [false, true] {
        var reached := false
        for at in 1..128 {
            counted := mem.Counting.New(sys.heap.Alloc())
            failer := if persistent { mem.Failing.NewFrom(counted.Alloc(), at) } else {
                mem.Failing.New(counted.Alloc(), at)
            }
            var a := try Arena.NewIn(failer.Alloc())
            old := Parse(&a, "name='saved'", Limits.Default()) else e {
                Assert(match e {
                    OutOfMemory { failer.Failed() > 0 }
                    _ { false }
                })
                a.Free()
                Assert(counted.Live() == 0 && counted.Bytes() == 0)
                continue
            }
            match Parse(&a, input, Limits.Default()) {
                ok(root) {
                    Assert(root.Len() == 100)
                    reached = failer.Failed() == 0
                }
                err(e) {
                    match e {
                        OutOfMemory {
                            Assert(failer.Failed() > 0)
                            if !persistent {
                                retry := Parse(&a, input, Limits.Default()).Must()
                                Assert(retry.Get("key99").Must().Get("items").Must().Len() == 3)
                            }
                        }
                        _ { Assert(false) }
                    }
                }
            }
            Assert(old.Get("name").Must().String().Must() == "saved")
            a.Free()
            Assert(counted.Live() == 0 && counted.Bytes() == 0)
            if reached {
                Assert(at > 2)
                try sys.Print("TOML points={n} persistent={persistent} peak={peak}\n",
                    (n: at - 1, persistent, peak: counted.Peak()))
                break
            }
        }
        Assert(reached)
    }
}

CheckTree(v: Value, depth: int): int {
    Assert(depth <= 16)
    var n := 0
    var count := 0
    for child in v.Children() {
        if v.Kind() == Kind.Table {
            Assert(v.Get(child.Name()).Must().Position().offset == child.Position().offset)
        }
        n += CheckTree(child, depth + 1)
        count += 1
    }
    Assert(count == v.Len())
    return 1 + n
}

DocumentHistory(sys: &System, data: []u8) {
    if data.Len() > 8192 { return }
    source := str.From(data) else return
    limits := Limits(bytes: 8192, nodes: 512, depth: 16)
    doc := Parse(sys.arena, source, limits) else e {
        match e {
            Invalid(line, column, offset, ..) {
                p := Position.After(data[..offset])
                Assert(p.line == line && p.column == column)
            }
            OutOfMemory { Assert(false) }
        }
        return
    }
    Assert(CheckTree(doc, 0) <= limits.nodes + 1)
    // A final comment on a fresh line cannot change the root.
    if data.Len() + 3 <= limits.bytes {
        extra := sys.arena.Fmt("{source}\n#\n", (source)).Must()
        more := Parse(sys.arena, extra, limits).Must()
        Assert(CheckTree(more, 0) == CheckTree(doc, 0))
    }
}

test "fuzz_config_toml" (sys: &System) {
    testing.FuzzSys(sys, DocumentHistory)
}
