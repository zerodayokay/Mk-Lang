// Why: metric handles and reports must not outlive their storage.
// What: TestTelemetryKitClient checks a public caller and invalid lifetimes.
// How: install, move the project and run with an empty Kit directory.

package std

import "testing"

func TestTelemetryKitClient(t *testing.T) {
	check := vendoredKitClient(t, "telemetry", "Telemetry client", 1)
	t.Run("drop", func(t *testing.T) {
		check(t, `import telemetry

export Drop(h: &telemetry.Histogram, io: Io) {
    _ = h.Start(io, none)
}
`, "E0402")
	})
	t.Run("twice", func(t *testing.T) {
		check(t, `import telemetry

export Twice(h: &telemetry.Histogram, io: Io) {
    t := h.Start(io, none)
    _ = t.Stop()
    _ = t.Stop()
}
`, "E0401")
	})
	t.Run("handle", func(t *testing.T) {
		check(t, `import telemetry

export After(a: mut Arena, table: []telemetry.Series): telemetry.Invalid|OutOfMemory!u64 {
    r := try telemetry.Registry.New(&a, table, 4)
    c := r.Counter("jobs_total", telemetry.NoLabels) else return 0
    a.Reset()
    return c.Value()
}
`, "E0501")
	})
	t.Run("recapture", func(t *testing.T) {
		check(t, `import telemetry

export ReplaceReport(r: &telemetry.Registry, d: mut []telemetry.Sample): telemetry.Short!int {
    before := try r.Capture(d)
    _ = try r.Capture(d)
    return before.Len()
}
`, "E0501")
	})
	t.Run("bounds", func(t *testing.T) {
		check(t, `import telemetry

export Change(a: &Arena, cuts: mut []u64): telemetry.Invalid|OutOfMemory!int {
    item := telemetry.Series(name: "size", kind: telemetry.Kind.Histogram(bounds: cuts[..]), labels: telemetry.NoLabels)
    table := [item]
    r := try telemetry.Registry.New(a, table[..], 1)
    cuts[0] = 0
    return r.Len()
}
`, "E0502")
	})
}
