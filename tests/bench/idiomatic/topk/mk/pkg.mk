// Why: a benchmark row builds an ordinary package.
// What: topk, a single executable with no dependencies.
// How: use the sources in this directory.

const Package = pkg.Package(
    name: "topk",
    bins: [pkg.Bin(name: "topk", root: ".")],
)
