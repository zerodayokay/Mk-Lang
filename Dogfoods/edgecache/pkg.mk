// Why: exercise a gateway against the public standard library.
// What: a single command with no third-party or native dependencies.
// How: build the replay, identity and protocol checks into edgecache.

const Package = pkg.Package(
    name: "edgecache",
    bins: [pkg.Bin(name: "edgecache", root: "src", subsystem: "console")],
)
