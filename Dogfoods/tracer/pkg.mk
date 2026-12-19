// Why: tracer is built as one package with one console program.
//
// What: The package description: the bin `tracer`, rooted at src/main, using the
// geometry Kit and no C sources or unsafe modules.
//
// How: A plain pkg.Package value; the build reads it, nothing runs it.

const Package = pkg.Package(
    name: "tracer",
    bins: [pkg.Bin(
        name: "tracer",
        root: "src/main",
        subsystem: "console",
    )],
    deps: [pkg.Dep(name: "geometry", kit: "geometry")],
)
