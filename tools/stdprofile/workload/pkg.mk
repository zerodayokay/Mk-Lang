// Why: stdprofile needs a runnable client of both std and Kits.
// What: a host console binary for repeatable measurements.
// How: declare each Kit dependency explicitly.

const Package = pkg.Package(
    name: "resources",
    mk: "0.14",
    bins: [pkg.Bin(name: "resources", root: ".", subsystem: "console")],
    deps: [
        pkg.Dep(name: "ecmaregex", kit: "ecmaregex"),
        pkg.Dep(name: "intl", kit: "intl"),
    ],
)
