// Why: scene is a portable 3D renderer and interactive viewer built on std.gpu,
// std.window, and std.image.
//
// What: the package manifest declaring the single console binary `scene` rooted
// at src/main, the geometry Kit and the Linux C library.
//
// How: a plain pkg.Package value read by mk build and tools/dogfood.

const Package = pkg.Package(
    name: "scene",
    bins: [pkg.Bin(name: "scene", root: "src/main", subsystem: "console")],
    deps: [pkg.Dep(name: "geometry", kit: "geometry")],
    links: [
        pkg.Link(name: "libc.so.6", kind: "dynamic", target: "x86_64-linux"),
        pkg.Link(name: "libc.so.6", kind: "dynamic", target: "aarch64-linux"),
    ],
)
