// Why: tools/bench builds a separate package for each Mk column.
// What: the mapentry benchmark.
// How: build a console executable with only standard library imports.

const Package = pkg.Package(
    name: "mapentry",
    bins: [pkg.Bin(name: "mapentry", root: ".")],
)
