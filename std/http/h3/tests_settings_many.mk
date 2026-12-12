// Why: large SETTINGS frames must preserve both bounded work and atomicity.
// What: exercise the 32-identifier spill, growth, duplicate checks and OOM.
// How: generate GREASE identifiers through the public varint writer, count
// allocation requests, and vary the duplicate's position across the table.

import std.mem

test "SETTINGS many unknown ids, duplicate detection across every growth" (sys: &System) {
    buf := try sys.arena.Slice[u8](MaxControlFrameBytes)
    var n := WriteSettingPair(buf, SettingQpackBlockedStreams, 9)
    f := mem.Failing.New(sys.heap.Alloc(), -1)
    for i in 0..2048 {
        n += WriteSettingPair(mut buf[n..], GreaseId(Cast[u64](i)), 0)
        if i == 31 {
            var small := InitialSettings
            try small.Apply(f.Alloc(), buf[..n])
            Assert(f.Requests() == 0 && small.qpack_blocked_streams == 9)
        }
    }
    var good := InitialSettings
    try good.Apply(f.Alloc(), buf[..n])
    Assert(good.qpack_blocked_streams == 9)
    // One initial reserve and at most a resize plus a replacement
    // allocation for each doubling from 64 to 2048 slots.
    Assert(f.Requests() <= 11)
    for i in [0, 31, 32, 127, 255, 512, 2047] {
        k := WriteSettingPair(mut buf[n..], GreaseId(Cast[u64](i)), 2)
        var st := InitialSettings
        st.Apply(sys.heap.Alloc(), buf[..n + k]) else e {
            match e {
                Violation(code, stream) { Assert(code == H3SettingsError && stream == -1) }
                _ { Assert(false) }
            }
            Assert(st.qpack_blocked_streams == 0)
            continue
        }
        Assert(false)
    }
}

test "SETTINGS many unknown ids survive long common prefixes and OOM" (sys: &System) {
    var buf: [1024]u8 = [0; 1024]
    var n := WriteSettingPair(mut buf, SettingMaxFieldSectionSize, 512)
    for i in 0..96 {
        n += WriteSettingPair(mut buf[n..], (Cast[u64](i) << 55) | 12, 0)
    }
    for k in 0..2 {
        count := mem.Counting.New(sys.heap.Alloc())
        f := mem.Failing.NewFrom(count.Alloc(), k)
        var st := InitialSettings
        st.Apply(f.Alloc(), buf[..n]) else e {
            match e {
                OutOfMemory { Assert(st.max_field_section_size.IsNone()) }
                _ { Assert(false) }
            }
            Assert(count.Bytes() == 0)
            continue
        }
        Assert(false)
    }
    var st := InitialSettings
    try st.Apply(sys.heap.Alloc(), buf[..n])
    Assert(st.max_field_section_size.Must() == 512)
}
