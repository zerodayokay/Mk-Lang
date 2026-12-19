// Why: a service can monitor different pools without changing its drivers.
// What: a client of the SQL Server, PostgreSQL, Redis and telemetry Kits.
// How: install all four in the application. Each Kit stays independent.

const Package = pkg.Package(
    name: "telemetry_pools",
    mk: "0.14",
    deps: [
        pkg.Dep(name: "telemetry", kit: "telemetry"),
        pkg.Dep(name: "pg", kit: "pg"),
        pkg.Dep(name: "mssql", kit: "mssql"),
        pkg.Dep(name: "redis", kit: "redis"),
    ],
)
