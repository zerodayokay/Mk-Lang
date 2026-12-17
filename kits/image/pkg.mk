// Why: expose memory-safe, zero-unsafe image decoders for JPEG, animated GIF,
// and WebP returning std.image.Image values under explicit dimension/byte bounds.
//
// What: the image kit package manifest.
//
// How: pure safe Mk package with no unsafe modules or platform FFI.

const Package = pkg.Package(
    name: "image",
    mk: "0.14",
)
