// Why: a policy preview must work after the Kit moves.
// What: an offline client of the sandbox Kit.
// How: declare the dependency directly and check a relocated copy.

const Package = pkg.Package(
    name: "sandbox_client",
    mk: "0.14",
    deps: [pkg.Dep(name: "sandbox", kit: "sandbox")],
)
