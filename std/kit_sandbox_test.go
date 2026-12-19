// Why: the serialized limits borrow the preview arena.
// What: TestSandboxKitClient checks policy projection and invalidation.
// How: install a fresh copy, relocate the vendored Kit and check a caller
// that resets the arena too early.

package std

import "testing"

func TestSandboxKitClient(t *testing.T) {
	check := vendoredKitClient(t, "sandbox", "Sandbox client", 1)
	check(t, `import sandbox

export Size(a: mut Arena): sandbox.Error!int {
    win := sandbox.Platform(os: Os.Windows, arch: Arch.X64)
    report := try win.PreviewJob(&a, "", sandbox.DefaultWorkerJobLimits())
    a.Reset()
    return report.extended.Len()
}
`, "E0501")
}
