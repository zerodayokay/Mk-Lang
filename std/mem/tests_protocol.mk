// Why: a reused slot and a late callback must never exchange payloads.
// What: phantom representation, stale handles, and linear payload transfer.
// How: reuse an arena slot, then collect each variant once.

struct ProtocolDomain {}
linear struct ProtocolResource {
    id: int
}

test "domain handles preserve size and refuse reuse" (sys: &System) {
    Assert(SizeOf[DomainHandle[ProtocolDomain, int]]() == 8)
    var pool := DomainPool[ProtocolDomain, int].New(sys.arena)
    first := try pool.Add(1)
    Assert(pool.Free(first))
    next := try pool.Add(2)
    Assert(pool.Get(first).IsNone())
    Assert(*pool.Get(next).Must() == 2)
    Assert(pool.Len() == 1)
}

CollectOutcome(result: Outcome[ProtocolResource, int]): int {
    match result.Take() {
        .Success(value) {
            ProtocolResource(id) := value
            return id
        }
        .Failure(reason) { return reason }
        .Canceled { return 0 }
    }
}

test "outcome transfers exactly one payload" {
    ok := Outcome[ProtocolResource, int].New(Completion.Success(value: ProtocolResource(id: 7)))
    err := Outcome[ProtocolResource, int].New(Completion.Failure(reason: 8))
    stop := Outcome[ProtocolResource, int].New(Completion.Canceled)
    Assert(CollectOutcome(ok) == 7)
    Assert(CollectOutcome(err) == 8)
    Assert(CollectOutcome(stop) == 0)
}
