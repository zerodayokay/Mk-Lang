// Why: native paths and job names use terminated strings. A caller
// should receive an error when its name cannot be sent intact.
// What: invalid names fail before appending a path or creating a handle.
// How: test the builder everywhere and a private empty job on Windows.

test "Sandbox names in Landlock rules are checked before insertion" (sys: &System) {
    var r := NewLandlockRuleset(sys.arena, LandlockFsReadFile, 0)
    for path in ["", "/tmp/a\0b"] {
        var rejected := false
        r.AllowPath(path, LandlockFsReadFile) else e { rejected = IsInvalidRuleErr(e) }
        Assert(rejected && r.path_rules.Len() == 0)
    }
}

test "Sandbox names for Windows jobs preserve the whole name or fail" (sys: &System) {
    if Target.os != Os.Windows { return }
    match CreateJob(sys.arena, sys.io, "\0test", DefaultWorkerJobLimits()) {
        ok(job) {
            _ = job.Close(sys.io)
            Assert(false)
        }
        err(e) { Assert(IsInvalidRuleErr(e)) }
    }
}
