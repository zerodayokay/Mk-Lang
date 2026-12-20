// Why: a caller can retain a frame only by copying it.
// What: an offline client of the image Kit.
// How: declare the dependency directly and check a relocated copy.

const Package = pkg.Package(
    name: "image_client",
    mk: "0.14",
    deps: [pkg.Dep(name: "image", kit: "image")],
)
