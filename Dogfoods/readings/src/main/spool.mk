// Why: a controller with a fixed per-batch grant needs to know whether
// it can store an entire sample series before sending the first frame.
// What: a bounded local spool with a sequence number on each sample.
// How: grow through the controller's allocator, stream the packed slots
// through a small writer and compare the checksum with a bulk byte view.

import src.budget
import std.hash
import std.mem
import std.text

struct Slot {
    seq: u32
    value: i32
}

struct Receipt {
    count: int
    bytes: int
    checksum: u32
}

Forward(crc: mut hash.Crc32cState, chunk: []u8): WriteError!void {
    crc.Bytes(chunk)
}

const Destination = text.Sink[hash.Crc32cState].New(Forward)

Digest(slots: []Slot): Problem!Receipt {
    if mem.OffsetOf[Slot]("value") != 4 || SizeOf[Slot]() != 8 { fail Inconsistent }
    var crc := hash.Crc32cState.New()
    var scratch := Zero[[29]u8]()
    capacity := scratch.Len()
    var writer := (&Destination).Writer(mut crc, mut scratch)
    bytes := mem.SliceAsBytes(slots)
    for i in 0..slots.Len() {
        if i + 4 < slots.Len() { mem.Prefetch(&slots[i + 4], false) }
        try writer.Bytes(mem.AsBytes(&slots[i]))
        tail := writer.Buffered()
        end := (i + 1) * SizeOf[Slot]()
        if tail.Len() > end || tail.Len() > capacity { fail Inconsistent }
        for j in 0..tail.Len() {
            if tail[j] != bytes[end - tail.Len() + j] { fail Inconsistent }
        }
    }
    try writer.Flush()
    if writer.Buffered().Len() != 0 { fail Inconsistent }
    check := crc.Sum()
    if check != hash.Crc32c(bytes) { fail Inconsistent }
    return Receipt(count: slots.Len(), bytes: bytes.Len(), checksum: check)
}

Build(a: &Alloc, words: str): Problem!Receipt {
    var slots := HeapList[Slot].New(a)
    defer slots.Free(a)
    for token in words.Words() {
        n := token.ParseInt() else fail Invalid
        if n < -2147483648 || n > 2147483647 || slots.Len() >= 4096 { fail Invalid }
        try slots.Push(a, Slot(seq: Cast[u32](slots.Len()), value: Cast[i32](n)))
    }
    if slots.Len() == 0 { fail Invalid }
    return try Digest(slots[..])
}

Spool(sys: &System): Problem!void {
    args := sys.args
    if args.Len() != 4 { fail Invalid }
    limit := try Unsigned(args[2])
    if limit > 1 << 20 { fail Invalid }
    var receipt := Zero[Receipt]()
    var rejected := false
    var invalid := false
    var broken := false
    budget.With(sys.heap.Alloc(), Cast[int](limit), fn(a: &Alloc) {
        receipt = Build(a, args[3]) else e {
            match e {
                OutOfMemory { rejected = true }
                Invalid { invalid = true }
                _ { broken = true }
            }
            return
        }
    })
    if invalid { fail Invalid }
    if broken { fail Inconsistent }
    if rejected {
        try sys.Print("budget exhausted\n")
        return
    }
    try sys.Print(
        "samples {n} bytes {size} crc {crc}\n",
        (n: receipt.count, size: receipt.bytes, crc: receipt.checksum),
    )
}
