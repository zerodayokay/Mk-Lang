// Why: barcodes can be text and are case-sensitive.
// What: Labels cross-checks shortages and overages for arbitrary labels.
// How: retain owned keys in a TextMap, emit them in byte order, and reset
// the count table independently from the scratch space for the report.

Labels(sys: &System, a: &Alloc, arena: &Arena, plan: str, scan: str): Problem!void {
    if plan.Len() > 32_768 || scan.Len() > 32_768 { fail Invalid }
    var labels := try TextMap[int].WithCapacity(a, 4)
    defer labels.Free(a)
    try labels.Reserve(a, 16)
    for source in [plan, scan] {
        for label in source.Words() {
            var e := labels.Entry(label)
            if e.Found() {
                *e.Value().Must() += 1
            } else {
                _ = try e.Insert(a, 1)
            }
        }
        // Planned counts become negative. After the scan the sign
        // convention in the printed adjustments is positive for a deficit.
        for (value, ..) in labels.IterMut() {
            *value = -*value
        }
    }
    labels.ShrinkToFit(a)
    Assert(labels.Len() <= labels.Cap())
    var keys := List[str].New(arena)
    for (key, value) in labels.Iter() {
        if *value != 0 {
            try keys.Push(try arena.Dup(key))
        }
    }
    ids := keys.Done()
    ids.Sort(fn(x: &str, y: &str): bool { return *x < *y })
    var line := Text.New(arena)
    for id in ids {
        Assert(labels.Has(id))
        n := *labels.GetHashed(labels.KeyHash(id), id).Must()
        line.Clear()
        try {
            line.Push(id)
            line.PushChar(':')
            sys.Print("{size} {tag} {n}\n", (size: line.Len() - 1, tag: line.Str(), n))
        }
    }
    labels.Clear(a)
}
