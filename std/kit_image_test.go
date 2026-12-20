// Why: image displays borrow both the input and the reusable decoder canvas.
// What: TestImageKitClient checks a public caller and invalid lifetimes.
// How: install, move the project and run with an empty Kit directory.

package std

import "testing"

func TestImageKitClient(t *testing.T) {
	check := vendoredKitClient(t, "image", "Image client", 1)
	t.Run("next", func(t *testing.T) {
		check(t, `import image
import pixels = std.image

export Old(a: &Arena, data: []u8): pixels.Error!int {
    var reader := try image.FrameReader.New(a, data, image.DefaultLimits)
    frame := (try reader.Next()).Must()
    _ = try reader.Next()
    return frame.image.data.Len()
}
`, "E0501")
	})
	t.Run("current", func(t *testing.T) {
		check(t, `import image
import pixels = std.image

export Old(a: &Arena, data: []u8): pixels.Error!int {
    var reader := try image.FrameReader.New(a, data, image.DefaultLimits)
    _ = try reader.Next()
    frame := reader.Current().Must()
    _ = try reader.Next()
    return frame.image.data.Len()
}
`, "E0501")
	})
	t.Run("source", func(t *testing.T) {
		check(t, `import image
import pixels = std.image

export Change(a: &Arena, data: mut []u8): pixels.Error!bool {
    var reader := try image.FrameReader.New(a, data[..], image.DefaultLimits)
    data[0] = 0
    return (try reader.Next()).IsSome()
}
`, "E0502")
	})
	t.Run("reset", func(t *testing.T) {
		check(t, `import image
import pixels = std.image

export Reset(a: mut Arena, data: []u8): pixels.Error!bool {
    var reader := try image.FrameReader.New(&a, data, image.DefaultLimits)
    a.Reset()
    return (try reader.Next()).IsSome()
}
`, "E0501")
	})
	t.Run("snapshot", func(t *testing.T) {
		check(t, `import image
import pixels = std.image

export Retain(a: &Arena, dest: mut Arena, data: []u8): pixels.Error!int {
    var reader := try image.FrameReader.New(a, data, image.DefaultLimits)
    frame := (try reader.Next()).Must()
    keep := try frame.Clone(&dest)
    dest.Reset()
    return keep.image.data.Len()
}
`, "E0501")
	})
}
