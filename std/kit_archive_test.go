// Why: a caller cannot interleave writes or retain names across reads.
// What: TestArchiveKitClient exercises the public streaming API and five
// ownership diagnostics after vendoring.
// How: install, relocate and compile the client with an empty Kit path.

package std

import "testing"

func TestArchiveKitClient(t *testing.T) {
	check := vendoredKitClient(t, "archive", "Archive client", 1)
	t.Run("drop", func(t *testing.T) {
		check(t, `import archive

export Drop(a: &Arena, io: Io, w: mut Writer): archive.Error!void {
    _ = try archive.Encoder.New(a, io, w, archive.Format.Zip, archive.Limits.Default())
}
`, "E0402")
	})
	t.Run("double", func(t *testing.T) {
		check(t, `import archive

export Finish(a: &Arena, io: Io, w: mut Writer): archive.Error!void {
    var enc := try archive.Encoder.New(a, io, w, archive.Format.Zip, archive.Limits.Default())
    onerr enc.Abandon()
    try enc.Finish()
    enc.Abandon()
}
`, "E0401")
	})
	t.Run("writer", func(t *testing.T) {
		check(t, `import archive

export Interleave(a: &Arena, io: Io, w: mut Writer): archive.Error!void {
    var enc := try archive.Encoder.New(a, io, w, archive.Format.Zip, archive.Limits.Default())
    defer enc.Abandon()
    try w.Str("x")
}
`, "E0501")
	})
	t.Run("next", func(t *testing.T) {
		check(t, `import archive

export After(a: &Arena, io: Io, r: mut Reader): archive.Error!int {
    var d := try archive.Decoder.New(a, io, r, archive.Format.Zip, archive.Limits.Default())
    entry := (try d.Next()) else return 0
    _ = try d.Skip()
    return entry.name.Len()
}
`, "E0501")
	})
	t.Run("reset", func(t *testing.T) {
		check(t, `import archive

export During(a: mut Arena, io: Io, r: mut Reader): archive.Error!bool {
    var d := try archive.Decoder.New(&a, io, r, archive.Format.Zip, archive.Limits.Default())
    a.Reset()
    return (try d.Next()).IsSome()
}
`, "E0501")
	})
}
