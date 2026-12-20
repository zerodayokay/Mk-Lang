// Why: execution frequency alone cannot measure retained storage.
// What: one row per fixed workload, with named integer observations.
// How: keep output off the measured allocator. Take a snapshot at the
// start of steady work, then observe retention before and after cleanup.

import ecmaregex
import intl.locale
import std.csv
import std.mem

struct Start {
    alloc: int
    grow: int
    granted: int
    bytes: int
}

Start.Now(c: &mem.Counting): Start {
    t := c.Totals()
    return Start(
        alloc: t.alloc_requests,
        grow: t.grow_requests,
        granted: t.granted_bytes,
        bytes: c.Bytes(),
    )
}

Retained(w: mut Writer, c: &mem.Counting, begin: Start): WriteError!void {
    t := c.Totals()
    alloc := t.alloc_requests - begin.alloc
    grow := t.grow_requests - begin.grow
    granted := t.granted_bytes - begin.granted
    try Print(w, " alloc={alloc} grow={grow} granted={granted}", (alloc, grow, granted))
    try Print(
        w,
        " start={initial} held={held} peak={peak}",
        (initial: begin.bytes, held: c.Bytes(), peak: c.Peak()),
    )
}

After(w: mut Writer, c: &mem.Counting): WriteError!void {
    try Print(w, " live={live} bytes={bytes}\n", (live: c.Live(), bytes: c.Bytes()))
}

error BadRepetitions
error UnknownWorkload

const Names = [
    "append",
    "reserved",
    "hits",
    "churn",
    "unique",
    "prices",
    "ordered",
    "records",
    "matches",
    "collation",
    "keys",
]

export Main(
    sys: &System,
): OutOfMemory|WriteError|ecmaregex.Error|locale.InvalidLocale|csv.Error|ParseError|BadRepetitions|UnknownWorkload!void {
    if sys.args.Len() > 3 { fail BadRepetitions }
    runs := if sys.args.Len() >= 2 { Cast[int](try sys.args[1].ParseInt()) } else { 1 }
    if runs < 1 || runs > 4096 { fail BadRepetitions }
    for _ in 0..runs {
        if sys.args.Len() == 3 {
            try Once(sys, sys.args[2])
        } else {
            for name in Names {
                try Once(sys, name)
            }
        }
    }
}

// Repetitions release all inputs. The ordinary resource check visits
// every name once. tools/bench can request a single workload by name.
Once(
    sys: &System,
    name: str,
): OutOfMemory|WriteError|ecmaregex.Error|locale.InvalidLocale|csv.Error|UnknownWorkload!void {
    var w := sys.Stdout()
    if name == "append" || name == "reserved" {
        var storage: [65536]u8 = Zero()
        fixed := mem.Fixed.New(mut storage[..])
        list := mem.Counting.New(fixed.Alloc())
        try AppendRows(mut w, &list, name == "reserved")
        try After(mut w, &list)
        return
    }
    if name == "hits" {
        try Hits(mut w)
        return
    }
    if name == "churn" {
        try Churn(mut w)
        return
    }
    if name == "unique" {
        try Unique(mut w)
        return
    }
    if name == "ordered" {
        try Ordered(mut w)
        return
    }
    c := mem.Counting.New(sys.heap.Alloc())
    if name == "prices" {
        try Prices(mut w, &c)
    } else {
        var input := try Arena.New(sys.heap)
        defer input.Free()
        if name == "records" {
            try Records(mut w, &c, &input, sys.io)
        } else if name == "matches" {
            try Matches(mut w, &c, &input)
        } else if name == "collation" || name == "keys" {
            try Collation(mut w, &input, name == "keys")
            return
        } else {
            fail UnknownWorkload
        }
    }
    try After(mut w, &c)
}
