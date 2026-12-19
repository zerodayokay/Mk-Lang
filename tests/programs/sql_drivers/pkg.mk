// Why: applications choose a driver separately from the sql Kit.
// What: the cross-driver projection and transaction fixtures.
// How: opt in to each driver to exercise the matching generator.

const Package = pkg.Package(
    name: "sql_drivers",
    mk: "0.14",
    deps: [
        pkg.Dep(name: "sql", kit: "sql"),
        pkg.Dep(name: "pg", kit: "pg"),
        pkg.Dep(name: "mssql", kit: "mssql"),
        pkg.Dep(name: "sqlite", kit: "sqlite"),
    ],
)
