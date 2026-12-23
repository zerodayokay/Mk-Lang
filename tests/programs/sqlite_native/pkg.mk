// Why: tests need a second process, and one that stops in the middle of a
// commit, which a test block cannot be.
// What: the program kit_sqlitenative_test.go builds and runs.
// How: faults.c sits between SQLite's native file layer and the system calls.

const Package = pkg.Package(
    name: "sqlite_native",
    mk: "0.15",
    bins: [pkg.Bin(name: "faults", root: ".", subsystem: "console")],
    deps: [
        pkg.Dep(name: "sqlite", kit: "sqlite"),
        pkg.Dep(name: "sqlitenative", kit: "sqlitenative"),
    ],
    c_sources: [pkg.CSource(path: "faults.c")],
    unsafe_modules: ["."],
)
