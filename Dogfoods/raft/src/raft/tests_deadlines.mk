// Why: a burst of valid Append messages can reset one election many times
// before the driver calls Tick. A change of term must also stop heartbeats.
// What: tests of deadline storage, election resets and leader transitions.
// How: isolate the node's arena from the outbox and drive a fixed clock.

import std.coll
import std.mem

const FixedTiming = Params(
    election_min: 150,
    election_spread: 1,
    heartbeat: 150,
    stale_reads: false,
)

test "Raft deadlines retain no superseded elections between ticks" (sys: &System) {
    a := sys.heap.Alloc()
    count := mem.Counting.New(a)
    ar := try Arena.NewIn(count.Alloc())
    defer ar.Free()
    var n := try Node.New(&ar, 0, 3, FixedTiming, 7, 0)
    var out := coll.HeapDeque[Msg].New(a)
    defer out.Free(a)
    before := count.Peak()
    m := Msg.New(Kind.Append, 1, 0, 1)
    for i in 1..8193 {
        try n.Handle(a, mut out, &m, i64(i))
        Assert(out.PopFront().Must().ok)
    }
    Assert(count.Peak() == before)
    try n.Tick(a, mut out, 8192 + 149)
    Assert(n.ElectionCount() == 0 && out.Len() == 0)
    try n.Tick(a, mut out, 8192 + 150)
    Assert(n.ElectionCount() == 1 && n.CurrentRole() == Role.Candidate && out.Len() == 2)
}

test "Raft deadlines fire together once and stepping down cancels the heartbeat" (sys: &System) {
    a := sys.heap.Alloc()
    var n := try Node.New(sys.arena, 0, 3, FixedTiming, 7, 0)
    var out := coll.HeapDeque[Msg].New(a)
    defer out.Free(a)
    try n.Tick(a, mut out, 150)
    for _ in 0..2 {
        Assert(out.PopFront().Must().kind == Kind.Vote)
    }
    var vote := Msg.New(Kind.VoteReply, 1, 0, 1)
    vote.ok = true
    try n.Handle(a, mut out, &vote, 150)
    Assert(n.CurrentRole() == Role.Leader)
    for _ in 0..2 {
        Assert(out.PopFront().Must().kind == Kind.Append)
    }
    try n.Tick(a, mut out, 300)
    try n.Tick(a, mut out, 300)
    Assert(n.ElectionCount() == 1 && out.Len() == 2)
    for _ in 0..2 {
        Assert(out.PopFront().Must().kind == Kind.Append)
    }
    m := Msg.New(Kind.Append, 2, 0, 2)
    try n.Handle(a, mut out, &m, 301)
    Assert(out.PopFront().Must().kind == Kind.AppendReply)
    try n.Tick(a, mut out, 450)
    Assert(n.CurrentRole() == Role.Follower && out.Len() == 0)
    try n.Tick(a, mut out, 451)
    Assert(n.ElectionCount() == 2 && out.Len() == 2)
}
