// Why: an offline application should work from installed Kits alone.
// What: a small searchable expense register.
// How: choose the bundled SQLite build. The application-supplied test
// switches to the same public types and its own C build in a temporary copy.

const Package = pkg.Package(
    name: "sqlite_offline",
    mk: "0.14",
    bins: [pkg.Bin(name: "register", root: ".", subsystem: "console")],
    deps: [
        pkg.Dep(name: "sql", kit: "sql"),
        pkg.Dep(name: "sqlite", kit: "sqlite"),
    ],
)
