// Why: std.vm's sparse-bitmap Region, QueryPage, AsSharedBytes, and
// SharedRegion.CreateFile must work across large multi-GiB/1 TiB reservations
// without upfront bitmap commit spikes.
//
// What: unit tests for sparse 1 TiB Region reserve/commit/protect/decommit,
// QueryPage, Region.AsSharedBytes, and SharedRegion.CreateFile.
//
// How: reserves both small and 1 TiB regions, exercises commit/atomic read-write
// via AsSharedBytes, verifies QueryPage transitions, and tests file-backed
// SharedRegion persistence via CreateFile.

import std.atomic
import std.fs

test "vm sparse 1 TiB Region commit, AsSharedBytes, QueryPage, protect, decommit" {
    ps := PageSize()
    Assert(ps >= 4096)
    // Reserve 1 TiB (triggers sparse two-level bitmap, committing only 1 directory page).
    tib := 1_099_511_627_776
    var r := try Reserve(tib, 65536)
    defer r.Release()
    Assert(r.Size() == tib)
    Assert(r.Base() != 0 && (r.Base() & 65535) == 0)

    // Pick an offset deep inside the 1 TiB range (512 GiB).
    off := 549_755_813_888
    if QuerySupported() {
        q0 := r.QueryPage(off)
        Assert(q0.ok && q0.reserved && !q0.committed)
    }

    try r.Commit(off, ps)
    if QuerySupported() {
        q1 := r.QueryPage(off)
        Assert(q1.ok && q1.committed && q1.prot == Prot.ReadWrite)
    }

    sb := r.AsSharedBytes(off, ps)
    sb.Store64(0, 0x1122_3344_5566_7788, atomic.SeqCst)
    Assert(sb.Load64(0, atomic.SeqCst) == 0x1122_3344_5566_7788)

    try r.Protect(off, ps, Prot.Read)
    if QuerySupported() {
        q2 := r.QueryPage(off)
        Assert(q2.ok && q2.committed && q2.prot == Prot.Read)
    }
    Assert(sb.Load64(0, atomic.SeqCst) == 0x1122_3344_5566_7788)

    r.Decommit(off, ps)
    if QuerySupported() {
        q3 := r.QueryPage(off)
        Assert(q3.ok && q3.reserved && !q3.committed)
    }
}

test "vm SharedRegion.CreateFile and AsSharedBytes" (sys: &System) {
    var ar := try Arena.New(sys.heap)
    defer ar.Free()
    tmp := try fs.TempDir(&ar, sys.io)
    var rnd: [8]u8 = [0; 8]
    try sys.io.Random(mut rnd)
    var hex: [16]u8 = [0; 16]
    digits := "0123456789abcdef".AsBytes()
    for i in 0..8 {
        hex[2 * i] = digits[Cast[int](rnd[i] >> 4)]
        hex[2 * i + 1] = digits[Cast[int](rnd[i] & 15)]
    }
    hstr := str.From(&hex).Must()
    dir := try ar.Fmt("{t}/mk-vm-perimeter-{h}", (t: tmp, h: hstr))
    try fs.MakeDirAll(sys.io, dir)
    defer fs.RemoveAll(sys.io.NoCancel(), dir) else {}
    path := try ar.Fmt("{p}/crash.bin", (p: dir))
    unsafe "crash.bin is private to this temp dir and never truncated externally" {
        var sr := try SharedRegion.CreateFile(sys.io, path, 4096)
        Assert(sr.Size() == 4096)
        sb := sr.AsSharedBytes()
        sb.Store32(0, 0xCAFE_BABE, atomic.SeqCst)
        Assert(sb.Load32(0, atomic.SeqCst) == 0xCAFE_BABE)
        sr.Release()
    }
    // Re-read the file via std.fs to verify bytes persisted on disk.
    raw_bytes := try fs.ReadBytes(&ar, sys.io, path)
    Assert(raw_bytes.Len() == 4096)
    Assert(raw_bytes[0] == 0xBE && raw_bytes[1] == 0xBA && raw_bytes[2] == 0xFE && raw_bytes[3] == 0xCA)
}
