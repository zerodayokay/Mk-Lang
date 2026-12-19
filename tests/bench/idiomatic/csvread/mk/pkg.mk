// Why: tools/bench builds a separate package for each Mk column.
// What: the csvread benchmark.
// How: build a console executable with only standard library imports.

const Package = pkg.Package(
    name: "csvread",
    bins: [pkg.Bin(name: "csvread", root: ".")],
)
