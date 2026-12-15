// Why: verify macOS Seatbelt SBPL policy generation, path/port validation,
// escaping, cross-OS UnsupportedTarget checks, and live macOS kernel containment.
//
// What: unit tests for SeatbeltProfile and live macOS ApplySeatbelt test.
//
// How: renders SBPL across every rule combination on all hosts and enforces a
// live read/no-spawn Seatbelt profile on Os.Macos.

import std.fs
import std.proc

const SeatbeltTestProcLimit: int = 4096

test "SeatbeltProfile validates paths and ports and renders strict deny-default SBPL" (sys: &System) {
    a := sys.arena
    var p := NewSeatbeltProfile(a)
    p.AllowReadPath(a, "/var/folders/tenant_a").Must()
    p.AllowReadPath(a, "/opt/app\"quoted\\dir").Must()
    p.AllowWritePath(a, "/tmp/out").Must()
    p.AllowNetConnectPort(443).Must()
    p.AllowNetBindPort(8080).Must()

    sbpl := p.RenderSbpl(a).Must()
    Assert(sbpl.Has("(version 1)\n(deny default)\n"))
    Assert(sbpl.Has("(allow file-read-data (subpath \"/var/folders/tenant_a\"))\n"))
    Assert(sbpl.Has("(allow file-read-data (subpath \"/private/var/folders/tenant_a\"))\n"))
    Assert(sbpl.Has("(allow file-read-data (subpath \"/opt/app\\\"quoted\\\\dir\"))\n"))
    Assert(sbpl.Has("(allow file-write* (subpath \"/tmp/out\"))\n"))
    Assert(sbpl.Has("(allow file-write* (subpath \"/private/tmp/out\"))\n"))
    Assert(sbpl.Has("(deny process-fork)\n(deny process-exec*)\n"))
    Assert(sbpl.Has("(allow network-outbound (remote tcp \"*:443\"))\n"))
    Assert(sbpl.Has("(allow network-bind (local tcp \"*:8080\"))\n"))
    Assert(sbpl.Has("(allow network-inbound (local tcp \"*:8080\"))\n"))

    // Reject relative, empty, control-byte paths and port 0.
    var bad_rel := false
    _ = p.AllowReadPath(a, "relative/path") else err {
        bad_rel = IsInvalidRuleErr(err)
    }
    Assert(bad_rel)
    var bad_ctl := false
    _ = p.AllowWritePath(a, "/tmp/bad\nline") else err {
        bad_ctl = IsInvalidRuleErr(err)
    }
    Assert(bad_ctl)
    var bad_port := false
    _ = p.AllowNetConnectPort(0) else err {
        bad_port = IsInvalidRuleErr(err)
    }
    Assert(bad_port)
}

test "ApplySeatbelt fails with UnsupportedTarget outside macOS and confines process on macOS" (sys: &System) {
    a := sys.arena
    io := sys.io
    if Target.os != Os.Macos {
        var p := NewSeatbeltProfile(a)
        p.AllowReadPath(a, "/tmp").Must()
        var unsup := false
        _ = ApplySeatbelt(a, io, &p) else err {
            unsup = IsUnsupportedTargetErr(err)
        }
        Assert(unsup)
        return
    }

    base := fs.TempDir(a, io) else { "/tmp" }
    var rnd: [8]u8 = [0; 8]
    io.Random(mut rnd) else {}
    tag := u64(rnd[0]) * 256 + u64(rnd[1])
    root := a.Fmt("{b}/mk_seatbelt_test_{t}", (b: base, t: tag)).Must()
    dir_a := a.Fmt("{r}/a", (r: root)).Must()
    dir_b := a.Fmt("{r}/b", (r: root)).Must()
    fs.MakeDirAll(io, dir_a).Must()
    fs.MakeDirAll(io, dir_b).Must()
    file_a := a.Fmt("{d}/ok.txt", (d: dir_a)).Must()
    file_b := a.Fmt("{d}/denied.txt", (d: dir_b)).Must()
    fs.WriteAll(io, file_a, "ALLOWED".AsBytes()).Must()
    fs.WriteAll(io, file_b, "SECRET".AsBytes()).Must()

    var prof := NewSeatbeltProfile(a)
    prof.AllowReadPath(a, dir_a).Must()
    prof.SetAllowProc(false)
    ApplySeatbelt(a, io, &prof).Must()

    // Allowed path still readable.
    got_a := fs.ReadText(a, io, file_a).Must()
    Assert(got_a == "ALLOWED")

    // Disallowed sibling path is refused by kernel Seatbelt MAC.
    var denied_read := false
    _ = fs.ReadText(a, io, file_b) else {
        denied_read = true
    }
    Assert(denied_read)

    // Spawning a child process is refused by kernel Seatbelt MAC.
    var argv: [2]str = ["/bin/echo", "escape"]
    var denied_spawn := false
    _ = proc.Run(a, io, &argv, "".AsBytes(), SeatbeltTestProcLimit) else {
        denied_spawn = true
    }
    Assert(denied_spawn)
}
