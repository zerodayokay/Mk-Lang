// Why: a compiled backend can be unavailable on a particular system.
// What: guarded probes of the native interface and explicit rejection
// of incompatible operations.
// How: run inside mk test's isolated process. Never assign a job. Only
// try Landlock in a single-threaded process with a reported ABI.

test "Sandbox native job query agrees with the portable preview" (sys: &System) {
    a := sys.arena
    limits := DefaultWorkerJobLimits()
    if !Current.Supports(Facility.Job) {
        match CreateJob(a, sys.io, "", limits) {
            ok(job) {
                _ = job.Close(sys.io)
                Assert(false)
            }
            err(e) { Assert(IsUnsupportedTargetErr(e)) }
        }
        return
    }
    preview := try Current.PreviewJob(a, "", limits)
    want := try DecodeJobExtLimits(preview.extended)
    job := try CreateJob(a, sys.io, "", limits)
    defer { _ = job.Close(sys.io) }
    got := try job.QueryLimits(a, sys.io)
    Assert(got.active_process_limit == want.active_process_limit)
    Assert(got.job_mem_bytes == want.job_mem_bytes)
    Assert(got.per_process_mem_bytes == want.per_process_mem_bytes)
    Assert(got.kill_on_job_close == want.kill_on_job_close)
    try sys.Print("queried private job\n")
}

test "Sandbox native Landlock reports the kernel result separately" (sys: &System) {
    a := sys.arena
    var r := NewLandlockRuleset(a, LandlockFsReadFile, 0)
    try r.AllowPath("/", LandlockFsReadFile)
    if !Current.Supports(Facility.Landlock) {
        match ApplyLandlockExact(a, &r) {
            ok(_) { Assert(false) }
            err(e) { Assert(IsUnsupportedTargetErr(e)) }
        }
        return
    }
    abi := LandlockAbi() else e {
        match e {
            OsFailed(code, ..) {
                try sys.Print("ABI query unavailable, errno {code}\n", (code))
                return
            }
            _ { fail e }
        }
    }
    try (try Current.PreviewLandlock(&r, abi)).RequireExact()
    if try ProcessThreadCount() != 1 {
        match ApplyLandlockExact(a, &r) {
            ok(_) { Assert(false) }
            err(e) { Assert(IsInvalidRuleErr(e)) }
        }
        try sys.Print("ABI {abi}, multi-threaded process refused\n", (abi))
        return
    }
    var extra := NewLandlockRuleset(a, LandlockFsReadFile | (u64(1) << 63), 0)
    try extra.AllowPath("/", LandlockFsReadFile)
    match ApplyLandlockExact(a, &extra) {
        ok(_) { Assert(false) }
        err(e) { Assert(IsInvalidRuleErr(e)) }
    }
    try ApplyLandlockExact(a, &r)
    try sys.Print("ABI {abi}, applied the exact ruleset\n", (abi))
}
