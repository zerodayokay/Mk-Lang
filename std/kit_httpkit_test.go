// Why: buffers reused by a decoder must remain exclusively borrowed.
// What: TestHTTPKitClient checks a public client and four invalid lifetimes.
// How: install the Kit, move the project and check without a Kit path.

package std

import "testing"

func TestHTTPKitClient(t *testing.T) {
	check := vendoredKitClient(t, "httpkit", "HTTP client", 1)
	t.Run("next", func(t *testing.T) {
		check(t, `import httpkit.form

export After(a: &Arena, io: Io, r: mut Reader, w: mut Writer): form.InputError|WriteError|OutOfMemory!int {
    var d := try form.Decoder.New(a, io, mut r, "demo", form.Limits.Default())
    h := (try d.Next()) else return 0
    _ = try d.Copy(mut w)
    return h.name.Len()
}
`, "E0501")
	})
	t.Run("reader", func(t *testing.T) {
		check(t, `import httpkit.form

export Interleave(a: &Arena, io: Io, r: mut Reader): form.InputError|OutOfMemory!bool {
    var d := try form.Decoder.New(a, io, mut r, "demo", form.Limits.Default())
    var b: [1]u8 = Zero()
    _ = try r.Read(mut b)
    return (try d.Next()).IsSome()
}
`, "E0501")
	})
	t.Run("reset", func(t *testing.T) {
		check(t, `import httpkit.form

export During(a: mut Arena, io: Io, r: mut Reader): form.InputError|OutOfMemory!bool {
    var d := try form.Decoder.New(&a, io, mut r, "demo", form.Limits.Default())
    a.Reset()
    return (try d.Next()).IsSome()
}
`, "E0501")
	})
	t.Run("offers", func(t *testing.T) {
		check(t, `import httpkit
import std.http

export Coding(a: mut Arena, h: []http.Header): httpkit.Invalid|OutOfMemory!int {
    offers := [try a.Fmt("{token}", (token: "identity"))]
    name := (try httpkit.SelectEncoding(h, offers[..])) else return 0
    a.Reset()
    return name.Len()
}
`, "E0501")
	})
}
