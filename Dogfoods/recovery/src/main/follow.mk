// Why: filesystem notifications can arrive together. Processing a fixed
// number of frames per event can skip a transfer or apply it twice.
// What: a second ledger that follows the journal using change events.
// How: each notification triggers a fresh size check. Replay from the
// follower's own sequence to the current end and compare with the writer.

import std.fs
import std.time

CatchUp(io: Io, reader: mut Ledger): StoreError!void {
    file := try fs.Open(io, Journal)
    defer file.Abandon()
    length := try file.Size(io)
    if length < 0 || length > JournalLimit { fail WrongSize }
    if length % i64(FrameBytes) != 0 { fail PartialFrame }
    end := Cast[int](length) / FrameBytes
    if end < reader.seq { fail OutOfOrder }
    var next := *reader
    for next.seq < end {
        frame := try ReadFrame(&file, io, next.seq + 1)
        try Replay(mut next, &frame)
    }
    *reader = next
}

Changed(event: &fs.WatchEvent): bool {
    match event.kind {
        fs.WatchKind.Modify { return event.path == "journal" }
        fs.WatchKind.Overflow { return true }
        _ { return false }
    }
}

Follow(sys: &System, io: Io, args: []str): RunError!void {
    if args.Len() == 0 || args.Len() > MaxFrames { fail Usage }
    for arg in args {
        _ = try ParseTransfer(arg)
    }
    try Bootstrap(sys.arena, io)
    options: fs.WatchOptions = fs.DefaultWatchOptions
    var watcher := try fs.Watch(sys.arena, io, Journal, options)
    defer watcher.Close(io)
    var writer := Ledger.New()
    var reader := Ledger.New()
    var scratch := try Arena.New(sys.heap)
    defer scratch.Free()
    for arg in args {
        transfer := try ParseTransfer(arg)
        try Commit(io, mut writer, transfer)
        // The deadline advances only on the simulated clock. If a change
        // is lost, the follower fails instead of waiting forever.
        scope pending := io.Scope() {
            pending.CancelAfter(time.Seconds(1))
            for reader.seq < writer.seq {
                event := try watcher.Next(&scratch, io)
                if Changed(&event) {
                    try CatchUp(io, mut reader)
                }
            }
        }
        scratch.Reset()
        if !reader.Same(&writer) { fail Mismatch }
    }
    try CheckDisk(io, reader)
    try sys.Print("transfers {n} credits {total}\n", (n: reader.seq, total: Supply))
}
