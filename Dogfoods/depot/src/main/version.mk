// Why: a client can still be reading the previous scan during publication.
// What: AppendBatch publishes another batch of 16-bit bin numbers and
// reports both the retained and the newly visible totals.
// How: store the little-endian wire representation in an immutable arena.
// A reader gets a clone, and a bounded view limits access to the new tail.

import std.binary
import std.mem

struct Manifest {
    bytes: []u8
}

struct Batch {
    bins: []int
}

BlockBytes(size: int, alignment: int): int {
    return size
}

ExtendBatch(ar: &Arena, old: &Manifest, batch: mut Batch): OutOfMemory!Manifest from ar {
    start := old.bytes.Len()
    bytes := try ar.Slice[u8](start + 2 * batch.bins.Len())
    for i in 0..start {
        bytes[i] = old.bytes[i]
    }
    order := binary.Little
    for i in 0..batch.bins.Len() {
        order.PutI16(bytes, start + 2 * i, Cast[i16](batch.bins[i])) else {
            Assert(false)
        }
    }
    return Manifest(bytes: bytes[..])
}

StartBatch(ar: &Arena, batch: mut Batch): OutOfMemory!Manifest from ar {
    empty := Manifest(bytes: "".AsBytes())
    return try ExtendBatch(ar, &empty, batch)
}

Tail(data: &Manifest, n: int): Manifest from data {
    return Manifest(bytes: data.bytes[2 * n..])
}

SumBins(m: &Manifest, order: binary.Order, total: mut int) *total into total {
    *total = 0
    for i in 0..m.bytes.Len() / 2 {
        id := order.U16(m.bytes, i * 2) else {
            Assert(false)
            return
        }
        *total += int(id)
    }
}

AppendBatch(sys: &System, plan: []int, more: []int): Problem!void {
    var input := Batch(bins: plan)
    var extra := Batch(bins: more)
    n := (plan.Len() + more.Len()) * 2
    bound := mem.FrozenArena[Manifest].HeldForSlice(n, BlockBytes)
    if bound > 32 * 1024 {
        fail Invalid
    }
    first := try mem.FrozenArena[Manifest].New[Batch, OutOfMemory](sys.heap, mut input, StartBatch)
    defer { _ = first.Free() }
    reader := first.Clone()
    defer { _ = reader.Free() }
    next := try first.Next[Batch, OutOfMemory](mut extra, ExtendBatch)
    defer { _ = next.Free() }
    Assert(next.HeldBy(BlockBytes) == bound)
    var prior := 0
    var tail := 0
    var current := 0
    reader.With(binary.Little, mut prior, SumBins)
    next.WithView(plan.Len(), Tail, binary.Little, mut tail, SumBins)
    next.With(binary.Little, mut current, SumBins)
    Assert(prior + tail == current)
    try sys.Print(
        "previous {prior} appended {tail} current {current} bytes {n}\n",
        (prior, tail, current, n),
    )
}
