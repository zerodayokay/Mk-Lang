// Why: a ZIP file from a pipe may not report lengths until after the data.
// What: an offline reader and writer using only public operations.
// How: keep a fixed-size destination and inspect the validated directory.

import archive
import std.text

test "Archive client validates the directory and copies one body" (sys: &System) {
    a := sys.arena
    limits := archive.Limits.Default()
    var bytes: [1024]u8 = Zero()
    var target := text.Capped.New(mut bytes)
    {
        var w := target.Writer()
        var enc := try archive.Encoder.New(a, sys.io, mut w, archive.Format.Zip, limits)
        onerr enc.Abandon()
        var source := Reader.Of(b"hello")
        try enc.Add(archive.Entry.File("notes/hello.txt", none), mut source)
        try enc.Finish()
    }
    Assert(target.Dropped() == 0)
    var r := Reader.Of(target.Bytes())
    var d := try archive.Decoder.New(a, sys.io, mut r, archive.Format.Zip, limits)
    entry := (try d.Next()).Must()
    Assert(entry.name == "notes/hello.txt" && entry.size.IsNone())
    var copy: [5]u8 = Zero()
    var body := text.Capped.New(mut copy)
    var w := body.Writer()
    Assert(try d.Copy(mut w) == 5)
    Assert((try d.Next()).IsNone())
    Assert((try d.At(0)).Must().size.Must() == 5)
    Assert(str.From(body.Bytes()).Must() == "hello")
}
