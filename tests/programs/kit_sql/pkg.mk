// Why: check generated code outside the Kit.
// What: a caller with a single dependency.
// How: run it against installed and relocated vendored sources.

const Package = pkg.Package(
    name: "sql_client",
    mk: "0.14",
    deps: [pkg.Dep(name: "sql", kit: "sql")],
)
