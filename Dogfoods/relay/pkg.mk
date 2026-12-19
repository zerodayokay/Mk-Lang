// Why: mk needs a manifest to build the offline relay demonstration.
// What: one console program named relay.
// How: use the HTTP Kit for field syntax and std.http for transport.

const Package = pkg.Package(
    name: "relay",
    deps: [pkg.Dep(name: "httpkit", kit: "httpkit")],
    bins: [pkg.Bin(name: "relay", root: "src/main", subsystem: "console")],
)
