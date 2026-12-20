// Why: the same shelf can be scanned repeatedly and in different orders.
// What: depot compares a planned list of locations with a physical scan.
// How: parse both lists before reporting, limit storage and use separate
// indexes for quantities, presence and the order of a pick run.

import std.mem

const Bins = 4096
const Limit = 4096
error Invalid
type Problem = Invalid | OutOfMemory | WriteError

Locations(a: &Arena, s: str): Invalid|OutOfMemory![]int from a {
    var ids := List[int].New(a)
    if s == "-" {
        return ids.Done()[..]
    }
    try ids.Reserve(16)
    for w in s.Words() {
        if ids.Len() == Limit {
            fail Invalid
        }
        n := w.ParseInt() else fail Invalid
        if n < 0 || n >= i64(Bins) {
            fail Invalid
        }
        try ids.Push(Cast[int](n))
    }
    Assert(ids.Len() <= ids.Cap())
    return ids.Done()[..]
}

Run(sys: &System, alloc: &Alloc): Problem!void {
    args := sys.args
    if args.Len() != 4 {
        fail Invalid
    }
    var store := try Arena.NewIn(alloc)
    defer store.Free()
    if args[1] == "labels" {
        try Labels(sys, alloc, &store, args[2], args[3])
        return
    }
    old := try Locations(&store, args[2])
    if args[1] == "audit" {
        try Audit(sys, &store, old, args[3])
        return
    }
    now := try Locations(&store, args[3])
    match args[1] {
        "count" { try Counts(sys, alloc, &store, old, now) }
        "bins" { try Coverage(sys, alloc, &store, old, now) }
        "bands" { try Bands(sys, alloc, &store, old, now) }
        "fill" { try Fill(sys, alloc, &store, old, now) }
        "load" { try Loads(sys, alloc, &store, old, now) }
        "pick" { try Pick(sys, alloc, &store, old, now) }
        "route" { try Route(sys, alloc, &store, old, now) }
        "dock" { try Dock(sys, alloc, &store, old, now) }
        "restock" { try Restock(sys, alloc, &store, old, now) }
        "close" { try CloseShift(sys, alloc, &store, old, now) }
        "balance" { try Balance(sys, alloc, &store, old, now) }
        "append" { try AppendBatch(sys, old, now) }
        "buffer" { try BufferPlan(sys, alloc, old, now) }
        _ { fail Invalid }
    }
}

export Main(sys: &System): int {
    if sys.args.Len() == 2 && sys.args[1] == "--help" {
        sys.Print("depot COMMAND \"LIST\" \"LIST\" (use - for an empty numeric list)\n") else return 4
        sys.Print("count bins bands fill load pick route dock labels restock close balance append buffer\n") else return 4
        sys.Print("depot audit \"SCAN\" once|persistent\n") else return 4
        return 0
    }
    budget := mem.Limit.New(sys.heap.Alloc(), 16 << 20)
    Run(sys, budget.Alloc()) else e {
        Assert(budget.Bytes() == 0 && budget.Left() == 16 << 20)
        match e {
            Invalid {
                if sys.args.Len() > 1 && sys.args[1] == "audit" {
                    sys.PrintErr("expected audit \"SCAN\" once|persistent with bins 0..4095\n") else return 4
                    return 2
                }
                sys.PrintErr("expected a command and two lists of bin numbers 0..4095\n") else return 4
                return 2
            }
            OutOfMemory { return 3 }
            _ { return 4 }
        }
    }
    Assert(budget.Bytes() == 0)
    return 0
}
