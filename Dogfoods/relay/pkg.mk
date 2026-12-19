// Why: mk needs a manifest to build the offline relay demonstration.
// What: one console program named relay.
// How: use httpkit for fields and telemetry for optional snapshots.

const Package = pkg.Package(
    name: "relay",
    deps: [
        pkg.Dep(name: "httpkit", kit: "httpkit"),
        pkg.Dep(name: "telemetry", kit: "telemetry"),
    ],
    bins: [pkg.Bin(name: "relay", root: "src/main", subsystem: "console")],
)
