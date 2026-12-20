// Why: generators must be exercised from a separate caller.
// What: a minimal application with a single first-party dependency.
// How: test the consumer with both installed and vendored sources.

const Package = pkg.Package(
    name: "config_client",
    mk: "0.14",
    deps: [pkg.Dep(name: "config", kit: "config")],
)
