// Why: sorting a report repeatedly should not repeat normalization or
// silently compare weights produced under different settings.
//
// What: numeric length, levels, resolved options and provider boundaries.
//
// How: compare all pairs in a multilingual fixture against Collator.Compare,
// then sort the same rows repeatedly and count work and retained storage.

import blob
import locale
import std.mem

test "Collator compares numeric runs longer than 250 digits by magnitude" (sys: &System) {
    ar := sys.arena
    p := blob.BakedFull()
    loc := try locale.LookupMatcher(ar, &p, &["en-u-kn"], "en")
    c := try Collator.New(ar, &p, &loc, CollatorOptions.Default())
    for size in [249, 250, 251, 499, 500, 999] {
        var low := Text.New(ar)
        var high := Text.New(ar)
        try high.Push("1")
        for _ in 0..size {
            try low.Push("9")
            try high.Push("0")
        }
        Assert(try c.Compare(ar, low.Str(), high.Str()) == -1)
        Assert(try c.Compare(ar, high.Str(), low.Str()) == 1)
        x := try c.SortKey(ar, ar, low.Str())
        y := try c.SortKey(ar, ar, high.Str())
        Assert(x.Compare(&y).Must() == -1)
    }
}

CheckPairs(a: &Arena, scratch: mut Arena, c: &Collator, names: []str): OutOfMemory!int {
    var table := List[SortKey].New(a)
    for name in names {
        try table.Push(try c.SortKey(a, &scratch, name))
        scratch.Reset()
    }
    keys := table.Done()[..]
    var pairs := 0
    for i in 0..names.Len() {
        for j in 0..names.Len() {
            expected := try c.Compare(&scratch, names[i], names[j])
            scratch.Reset()
            Assert(keys[i].Compatible(&keys[j]))
            Assert(keys[i].Compare(&keys[j]).Must() == expected)
            pairs += 1
        }
    }
    return pairs
}

test "Collator key matches direct comparison across both profiles and all levels" (sys: &System) {
    a := sys.arena
    var work := try Arena.New(sys.heap)
    defer work.Free()
    names := ["", "ab", "a-b", "a", "A", "Å", "Ä", "z", "é", "e\u{301}", "e", "cote", "côte",
        "coté", "côté", "𠀋", "世界", "東京", "தமிழ்", "სკოლა", "02", "2", "10", "a0", "a10", "a2",
        "item20", "item3", "0", "…", "😀", "ß"]
    var pairs := 0
    for p in [blob.BakedFull(), blob.BakedMinimal()] {
        for tag in ["en-US", "en-u-kn-kf-upper", "sv-SE", "de-u-co-phonebk", "fr-CA"] {
            res := try locale.LookupMatcher(a, &p, &[tag], "en")
            for s in [Sensitivity.Base, Sensitivity.Accent, Sensitivity.Case, Sensitivity.Variant] {
                var opts := CollatorOptions.Default()
                opts.sensitivity = s
                for special in [false, true] {
                    opts.numeric = special
                    opts.ignore_punctuation = special
                    if special { opts.case_first = CaseFirst.Lower }
                    c := try Collator.New(a, &p, &res, opts)
                    pairs += try CheckPairs(a, mut work, &c, &names)
                }
            }
        }
    }
    Assert(pairs == 81920)
    try sys.Print("direct comparisons={pairs}\n", (pairs))
}

MakeKey(
    a: &Arena,
    temp: &Arena,
    p: &blob.Provider,
    lang: str,
    opts: CollatorOptions,
): locale.InvalidLocale|OutOfMemory!SortKey from a {
    res := try locale.LookupMatcher(temp, p, &[lang], "en")
    c := try Collator.New(temp, p, &res, opts)
    return try c.SortKey(a, temp, try temp.Dup("10"))
}

RejectPair(a: &SortKey, b: &SortKey) {
    Assert(!a.Compatible(b) && !b.Compatible(a))
    Assert(a.Compare(b).IsNone() && b.Compare(a).IsNone())
}

test "Collator keys outlive input and reject different settings or tables" (sys: &System) {
    a := sys.arena
    var temp := try Arena.New(sys.heap)
    defer temp.Free()
    full := blob.BakedFull()
    mini := blob.BakedMinimal()
    defaults := CollatorOptions.Default()
    k := try MakeKey(a, &temp, &full, "en-US", defaults)
    temp.Reset()
    other := try MakeKey(a, &temp, &full, "en-US", defaults)
    temp.Reset()
    Assert(k.Compatible(&other) && k.Compare(&other).Must() == 0)
    RejectPair(&k, &(try MakeKey(a, &temp, &mini, "en-US", defaults)))
    var newer := full
    newer.version_hash = newer.version_hash +% 1
    RejectPair(&k, &(try MakeKey(a, &temp, &newer, "en-US", defaults)))
    for tag in ["sv", "fr-CA", "en-US-u-kn", "en-US-u-kf-upper"] {
        different := try MakeKey(a, &temp, &full, tag, defaults)
        RejectPair(&k, &different)
    }
    var opts := defaults
    opts.usage = Usage.Search
    search := try MakeKey(a, &temp, &full, "en-US", opts)
    RejectPair(&k, &search)
    opts = defaults
    opts.ignore_punctuation = true
    punctuation := try MakeKey(a, &temp, &full, "en-US", opts)
    RejectPair(&k, &punctuation)
    opts = defaults
    opts.sensitivity = Sensitivity.Case
    cases := try MakeKey(a, &temp, &full, "en-US", opts)
    RejectPair(&k, &cases)
    opts = defaults
    opts.numeric = true
    from_option := try MakeKey(a, &temp, &full, "en-US", opts)
    from_tag := try MakeKey(a, &temp, &full, "en-US-u-kn", defaults)
    Assert(from_option.Compare(&from_tag).Must() == 0)
}

ReportKeys(
    a: &Arena,
    scratch: mut Arena,
    c: &Collator,
    clients: []str,
): OutOfMemory![]SortKey from a {
    var table := List[SortKey].New(a)
    try table.Reserve(clients.Len())
    for name in clients {
        try table.Push(try c.SortKey(a, &scratch, name))
        scratch.Reset()
    }
    return table.Done()[..]
}

test "Collator sorted report reuses one key per client across repeated sorts" (sys: &System) {
    a := sys.arena
    full := blob.BakedFull()
    loc := try locale.LookupMatcher(a, &full, &["fr-CA-u-kn"], "en")
    c := try Collator.New(a, &full, &loc, CollatorOptions.Default())
    places := ["Québec", "Москва", "Côte", "京都", "Köln", "Zürich", "Malmö", "თბილისი", "Coté", "통영"]
    var rows := List[str].New(a)
    for n in 1..17 {
        for place in places {
            try rows.Push(try a.Fmt("{place} {n}", (place, n)))
        }
    }
    clients := rows.Done()[..]
    retained := mem.Counting.New(sys.heap.Alloc())
    calls := mem.Failing.New(retained.Alloc(), -1)
    transient := mem.Counting.New(sys.heap.Alloc())
    var storage := try Arena.NewIn(calls.Alloc())
    onerr storage.Free()
    var scratch := try Arena.NewIn(transient.Alloc())
    onerr scratch.Free()
    keys := try ReportKeys(&storage, mut scratch, &c, clients)
    scratch.Free()
    Assert(transient.Live() == 0)
    var weight_bytes := 0
    for key in keys {
        weight_bytes += key.weights.Len() * 2
    }
    before := calls.Requests()
    direct := mem.Counting.New(sys.heap.Alloc())
    var pass := try Arena.NewIn(direct.Alloc())
    onerr pass.Free()
    expected := try a.Slice[int](clients.Len())
    got := try a.Slice[int](clients.Len())
    compares := Cell[int].New(0)
    normalizations := Cell[int].New(0)
    for round in 0..5 {
        for i in 0..clients.Len() {
            expected[i] = (i * 37 + round * 13) % clients.Len()
            got[i] = expected[i]
        }
        expected.Sort(fn(x: &int, y: &int): bool {
            if *x != *y { normalizations.Store(normalizations.Load() + 2) }
            return c.Compare(&pass, clients[*x], clients[*y]).Must() < 0
        })
        pass.Reset()
        got.Sort(fn(x: &int, y: &int): bool {
            compares.Store(compares.Load() + 1)
            return keys[*x].Compare(&keys[*y]).Must() < 0
        })
        for i in 0..clients.Len() {
            Assert(expected[i] == got[i])
        }
        Assert(calls.Requests() == before)
    }
    Assert(compares.Load() > clients.Len() * 5)
    descriptors := SizeOf[SortKey]() * clients.Len()
    Assert(normalizations.Load() > 10 * clients.Len())
    pass.Free()
    storage.Free()
    Assert(retained.Live() == 0 && direct.Live() == 0)
    try sys.Print(
        "rows={n} sorts=5 comparisons={ops} direct_normalizations={norm} weights={weight_bytes} descriptors={descriptors} retained={held} scratch={work} direct_pass={prior}\n",
        (n: clients.Len(), ops: compares.Load(), norm: normalizations.Load(), weight_bytes, descriptors, held: retained.Peak(),
            work: transient.Peak(), prior: direct.Peak()),
    )
}

test "Collator key failure releases work and leaves earlier keys intact" (sys: &System) {
    a := sys.arena
    full := blob.BakedFull()
    loc := try locale.LookupMatcher(a, &full, &["en-US"], "en")
    c := try Collator.New(a, &full, &loc, CollatorOptions.Default())
    var phrase := Text.New(a)
    for _ in 0..512 {
        try phrase.Push("e\u{301}東京")
    }
    input := phrase.Done()
    reference := try c.SortKey(a, a, input)
    old := try c.SortKey(a, a, "earlier")
    expected := try c.Compare(a, "earlier", input)
    for persistent in [false, true] {
        var reached := false
        for at in 0..128 {
            counted := mem.Counting.New(sys.heap.Alloc())
            f := if persistent {
                mem.Failing.NewFrom(counted.Alloc(), at)
            } else {
                mem.Failing.New(counted.Alloc(), at)
            }
            var storage := Arena.NewIn(f.Alloc()) else {
                Assert(at == 0 && counted.Live() == 0)
                continue
            }
            var work := Arena.NewIn(f.Alloc()) else {
                storage.Free()
                Assert(at == 1 && counted.Live() == 0)
                continue
            }
            prior := c.SortKey(&storage, &work, "earlier") else {
                work.Free()
                storage.Free()
                Assert(f.Failed() > 0 && counted.Live() == 0)
                continue
            }
            work.Reset()
            match c.SortKey(&storage, &work, input) {
                ok(k) {
                    Assert(k.Compare(&reference).Must() == 0)
                    reached = f.Failed() == 0
                }
                err(OutOfMemory) {
                    Assert(f.Failed() != 0)
                    work.Reset()
                    if !persistent {
                        retry := c.SortKey(&storage, &work, input).Must()
                        Assert(retry.Compare(&reference).Must() == 0)
                    }
                }
            }
            work.Free()
            Assert(prior.Compare(&old).Must() == 0)
            Assert(prior.Compare(&reference).Must() == expected)
            storage.Free()
            Assert(counted.Live() == 0 && counted.Bytes() == 0)
            if reached {
                Assert(at > 3)
                try sys.Print("refusals={at} persistent={persistent}\n", (at, persistent))
                break
            }
        }
        Assert(reached)
    }
}
