// Why: a full serial queue must preserve the start of the line and count
// each byte the interrupt handler cannot keep.
//
// What: InputRing and its Push operation.
//
// How: the bytes live inline, so the queue is ready before the heap. The
// admission rule can be exercised on a host without touching the UART.

import std.coll

struct InputRing {
    bytes: coll.FixedRing[u8, 512]
    received: u64
    dropped: u64
}

InputRing.Push(mut self, b: u8) {
    self.received += 1
    if self.bytes.TryPush(b).IsSome() {
        self.dropped += 1
    }
}

test "serial input preserves queued bytes and counts rejected bursts" {
    var q: InputRing = Zero()
    Assert(q.bytes.PopFront().IsNone())
    for i in 0..529 {
        q.Push(Trunc[u8](i))
    }
    Assert(q.received == 529 && q.dropped == 17 && q.bytes.Len() == 512)
    for i in 0..257 {
        Assert(q.bytes.PopFront().Must() == Trunc[u8](i))
    }
    for i in 0..260 {
        q.Push(Trunc[u8](i + 7))
    }
    Assert(q.received == 789 && q.dropped == 20 && q.bytes.Len() == 512)
    for i in 257..512 {
        Assert(q.bytes.PopFront().Must() == Trunc[u8](i))
    }
    for i in 0..257 {
        Assert(q.bytes.PopFront().Must() == Trunc[u8](i + 7))
    }
    Assert(q.bytes.PopFront().IsNone())
}
