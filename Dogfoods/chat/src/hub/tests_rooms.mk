// Why: Broadcast and WHO must visit every current member once in slot order.
// What: Room.NextMember on an empty room, a sparse room and all client slots.
// How: Join out of order across word boundaries, part a member, then fill
// the holes and walk the whole table.

test "Room.NextMember lists sparse and full rooms in slot order" {
    var rooms := Rooms.New()
    r := try rooms.Ensure("#general", "")
    Assert(rooms.At(r).NextMember(-1).IsNone())
    for slot in [MaxClients - 1, 64, 191, 63, 0] {
        try rooms.Join(r, slot)
    }
    try rooms.Part(r, 64)
    var after := -1
    for want in [0, 63, 191, MaxClients - 1] {
        after = rooms.At(r).NextMember(after).Must()
        Assert(after == want)
    }
    Assert(rooms.At(r).NextMember(after).IsNone())
    Assert(rooms.At(r).NextMember(0x7FFFFFFFFFFFFFFF).IsNone())
    for slot in 0..MaxClients {
        if !rooms.At(r).Has(slot) {
            try rooms.Join(r, slot)
        }
        Assert(rooms.At(r).NextMember(slot - 1).Must() == slot)
    }
    Assert(rooms.At(r).count == MaxClients)
}
