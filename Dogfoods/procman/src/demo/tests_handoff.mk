// Why: a reader can otherwise silently skip or repeat bytes at a refill.
// What: compare the child fingerprint with a whole-file hash.
// How: vary the file length on a simulated disk and read it twice.

import std.fs
import std.sim
import std.hash

test "procman handoff covers empty, exact, and partial last buffers" (sys: &System) {
    var disk := try sim.Sim.New(sys.arena, 613)
    defer disk.Free()
    io := disk.Io()
    data := try sys.arena.Slice[u8](8193)
    for i in 0..data.Len() { data[i] = Trunc[u8](i * 31 + i / 331) }
    for n in [0, 1, 4095, 4096, 4097, 8193] {
        try fs.WriteAll(io, "source", data[..n])
        var f := try fs.Open(io, "source")
        defer f.Abandon()
        want := hash.Sip13(data[..n], HashKey.Of(0, 0))
        for _ in 0..2 {
            (size, sum) := try Measure(io, &f)
            Assert(size == i64(n) && sum == want)
        }
    }
}
