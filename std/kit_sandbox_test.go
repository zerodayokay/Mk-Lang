// Why: the serialized limits and the command line borrow the preview arena.
// What: TestSandboxKitClient checks policy projection and invalidation.
// How: install a fresh copy, relocate the vendored Kit and check a caller
// that resets the arena too early.

package std

import "testing"

func TestSandboxKitClient(t *testing.T) {
	check := vendoredKitClient(t, "sandbox", "Sandbox client", 2)
	check(t, `import sandbox

export Size(command: &sandbox.ConfinedCommand, a: mut Arena): sandbox.Error!int {
    win := sandbox.Platform(os: Os.Windows, arch: Arch.X64)
    plan := try win.PreviewConfined(&a, command, sandbox.DefaultConfinedLimits())
    a.Reset()
    return plan.command_line.Len()
}
`, "E0501")
	check(t, `import sandbox

export Size(a: mut Arena): sandbox.Error!int {
    win := sandbox.Platform(os: Os.Windows, arch: Arch.X64)
    report := try win.PreviewJob(&a, "", sandbox.DefaultWorkerJobLimits())
    a.Reset()
    return report.extended.Len()
}
`, "E0501")
}
