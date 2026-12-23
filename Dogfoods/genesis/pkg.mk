// Why: the renderer needs only Mk and an adapter with compute support.
// What: the standalone Genesis program.
// How: use Mk's GPU, image and file libraries without native dependencies.

const Package = pkg.Package(
    name: "genesis",
    bins: [pkg.Bin(name: "genesis", root: "src/main", subsystem: "console")],
)
