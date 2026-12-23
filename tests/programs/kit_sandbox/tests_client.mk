// Why: a caller needs to check a policy on a different host.
// What: compare two ABI versions, query the compiled target and check a
// command for a Windows container.
// How: project one set of rules and one command without any native call.

import sandbox

test "Sandbox client previews a policy before choosing a backend" (sys: &System) {
    linux := sandbox.Platform(os: Os.Linux, arch: Arch.Arm64)
    rights := sandbox.LandlockFsReadFile | sandbox.LandlockFsTruncate
    var rules := sandbox.NewLandlockRuleset(sys.arena, rights, 0)
    try rules.AllowPath("/srv/receipts", sandbox.LandlockFsReadFile)
    older := try linux.PreviewLandlock(&rules, 1)
    Assert(older.dropped_fs == sandbox.LandlockFsTruncate)
    recent := try linux.PreviewLandlock(&rules, 5)
    try recent.RequireExact()
    Assert(recent.paths == 1 && recent.skipped_paths == 0)
    Assert(sandbox.Current.Supports(sandbox.Facility.Landlock) == (Target.os == Os.Linux))
}

test "Sandbox client checks an untrusted command before it runs" (sys: &System) {
    windows := sandbox.Platform(os: Os.Windows, arch: Arch.X64)
    args := ["--title", "a \"quoted\" name"]
    env := ["LOCALAPPDATA=C:\\Users\\me\\AppData\\Local"]
    var command := sandbox.NewConfinedCommand("C:\\stage\\tool.exe", &args, &env, "C:\\stage")
    limits := sandbox.DefaultConfinedLimits()
    plan := try windows.PreviewConfined(sys.arena, &command, limits)
    Assert(plan.command_line.EndsWith(" \"--title\" \"a \\\"quoted\\\" name\""))
    Assert(plan.job.job_mem_bytes == limits.memory_bytes && plan.denies_children)
    command.exe = "C:\\stage\\tool.cmd"
    match windows.PreviewConfined(sys.arena, &command, limits) {
        ok(_) { Assert(false) }
        err(sandbox.InvalidRule(reason)) { Assert(reason == "exe must end in .exe") }
        err(e) { fail e }
    }
}
