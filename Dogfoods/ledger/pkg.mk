// Why: exercise a real import and reporting workflow with installed Kits.
// What: the ledger console application.
// How: dependency selection is explicit. SQLite brings its own C build.

const Package = pkg.Package(
    name: "ledger",
    mk: "0.16",
    bins: [pkg.Bin(name: "ledger", root: "src/main", subsystem: "console")],
    deps: [
        pkg.Dep(name: "config", kit: "config"),
        pkg.Dep(name: "sql", kit: "sql"),
        pkg.Dep(name: "sqlite", kit: "sqlite"),
        pkg.Dep(name: "intl", kit: "intl"),
    ],
)
