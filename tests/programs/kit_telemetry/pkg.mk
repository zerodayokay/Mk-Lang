// Why: the snapshot writer must work on an offline host.
// What: an offline client of the telemetry Kit.
// How: declare the dependency directly and check a relocated copy.

const Package = pkg.Package(
    name: "telemetry_client",
    mk: "0.14",
    deps: [pkg.Dep(name: "telemetry", kit: "telemetry")],
)
