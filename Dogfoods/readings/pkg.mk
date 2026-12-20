// Why: check a batch of metered readings before accepting it.
// What: the readings console program.
// How: all commands run locally with bounded input.

const Package = pkg.Package(
    name: "readings",
    unsafe_modules: ["src/budget"],
    bins: [
        pkg.Bin(name: "readings", root: "src/main", subsystem: "console"),
    ],
)
