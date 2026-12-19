// Why: a caller needs to check a policy on a different host.
// What: compare two ABI versions and query the compiled target.
// How: project one set of rules without making any native calls.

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
