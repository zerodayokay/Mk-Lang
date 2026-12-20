// Why: a torn page or an extra record must never reach the register reader.
// What: one exact snapshot, a short one and a file longer than one page.
// How: use the same file three times on a simulated disk.

import std.fs
import std.sim
import std.vm
import std.atomic

test "wordlab accepts exactly one aligned page before reading registers" (sys: &System) {
    var disk := try sim.Sim.New(sys.arena, 319)
    defer disk.Free()
    io := disk.Io()
    page := vm.PageSize()
    buf := try sys.arena.Slice[u8](page + 1)
    for i in 0..8 { buf[page - 8 + i] = 55 }
    for n in [page - 1, page, page + 1] {
        try fs.WriteAll(io, "snapshot", buf[..n])
        bytes := ReadPage(sys.arena, io, "snapshot") else {
            Assert(n != page)
            continue
        }
        Assert(n == page && bytes.Len() == page)
        shared := atomic.SharedBytes.FromMut(bytes)
        Assert(shared.Load64(page - 8, atomic.Unordered) == 0x3737373737373737)
    }
}
