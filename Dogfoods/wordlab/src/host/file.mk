// Why: a snapshot needs to remain readable after the mapping is closed.
// What: persist a copy of the record to a temporary page, close its
// mapping and compare an ordinary file read with the original record.
// How: create a fresh directory exclusively. The CLI never supplies the
// output name. Follow a verified relative link where available and remove
// only entries in the new directory.

import std.fs
import std.vm
import std.runtime
import std.mem

// Distinguish snapshots of an unchanged bank. The cycle counter is a
// hardware sample. It has no promised conversion to elapsed time.
struct Stamp {
    nanos: u64
    cycles: u64
    producer: u64
}

export error SnapshotError

export Checkpoint(a: &Arena, io: Io, record: []u8): SnapshotError!void {
    dir := fs.TempDir(a, io) else fail SnapshotError
    var random: [16]u8 = [0; 16]
    io.Random(mut random) else fail SnapshotError
    var name: [32]u8 = [0; 32]
    hex := "0123456789abcdef".AsBytes()
    for i in 0..16 {
        name[i * 2] = hex[int(random[i] >> 4)]
        name[i * 2 + 1] = hex[int(random[i] & 15)]
    }
    leaf := str.From(&name).Must()
    fresh := a.Fmt("{dir}/wordlab-{leaf}", (dir, leaf)) else fail SnapshotError
    path := a.Fmt("{fresh}/bank", (fresh)) else fail SnapshotError
    fs.MakeDir(io, fresh) else fail SnapshotError
    onerr fs.Remove(io.NoCancel(), fresh) else {}
    onerr fs.Remove(io.NoCancel(), path) else {}
    stamp := Stamp(
        nanos: runtime.MonotonicNanos(),
        cycles: runtime.Cycles(),
        producer: runtime.ThreadId(),
    )
    prefix := mem.AsBytes(&stamp)
    if record.Len() > vm.PageSize() - prefix.Len() {
        fail SnapshotError
    }
    Save(io, path, prefix, record) else fail SnapshotError
    bytes := try ReadLatest(a, io, fresh, path)
    if bytes.Len() != vm.PageSize() {
        fail SnapshotError
    }
    for i in 0..bytes.Len() {
        expected := if i < prefix.Len() {
            prefix[i]
        } else if i - prefix.Len() < record.Len() {
            record[i - prefix.Len()]
        } else { u8(0) }
        if bytes[i] != expected {
            fail SnapshotError
        }
    }
    fs.Remove(io.NoCancel(), path) else fail SnapshotError
    fs.Remove(io.NoCancel(), fresh) else fail SnapshotError
}

Save(io: Io, path: str, prefix: []u8, record: []u8): vm.Error!void {
    unsafe "the fresh private directory and file are ours exclusively, no other writer can truncate it and the mapping ends before any removal" {
        var image := try vm.SharedRegion.CreateFile(io, path, vm.PageSize())
        defer image.Release()
        image.View().CopyOut(0, prefix)
        image.View().CopyOut(prefix.Len(), record)
    }
}

// Publish a stable name for the completed page. Where links require an
// unavailable privilege, read the private file by its original name.
ReadLatest(a: &Arena, io: Io, dir: str, path: str): SnapshotError![]u8 from a {
    latest := a.Fmt("{dir}/latest", (dir)) else fail SnapshotError
    fs.Symlink(io, "bank", latest) else e {
        match e {
            fs.Unsupported {
                // Never follow an existing entry after a failed publish.
                if Target.os != Os.Windows { fail SnapshotError }
                _ = fs.ReadLink(a, io, latest) else why {
                    match why {
                        fs.NotFound { return fs.ReadBytes(a, io, path) else fail SnapshotError }
                        _ { fail SnapshotError }
                    }
                }
                fail SnapshotError
            }
            _ { fail SnapshotError }
        }
    }
    onerr fs.Remove(io.NoCancel(), latest) else {}
    target := fs.ReadLink(a, io, latest) else fail SnapshotError
    if target != "bank" {
        fail SnapshotError
    }
    data := fs.ReadBytes(a, io, latest) else fail SnapshotError
    fs.Remove(io.NoCancel(), latest) else fail SnapshotError
    return data
}
