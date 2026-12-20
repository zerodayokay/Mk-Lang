// Why: archived reports must be portable between isolated builds.
// What: an offline client of the archive Kit.
// How: declare the dependency directly and check a relocated copy.

const Package = pkg.Package(
    name: "archive_client",
    mk: "0.14",
    deps: [pkg.Dep(name: "archive", kit: "archive")],
)
