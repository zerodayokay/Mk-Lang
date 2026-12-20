// Why: renderers use both precision modules in one program.
// What: an offline client of the geometry Kit.
// How: declare the dependency directly and check a relocated copy.

const Package = pkg.Package(
    name: "geometry_client",
    mk: "0.14",
    deps: [pkg.Dep(name: "geometry", kit: "geometry")],
)
