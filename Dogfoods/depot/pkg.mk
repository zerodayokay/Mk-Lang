// Why: compare counts, membership and pick order from two warehouse scans.
// What: the depot console program.
// How: commands accept bounded item lists, so they can run offline.

const Package = pkg.Package(
    name: "depot",
    bins: [
        pkg.Bin(name: "depot", root: "src/main", subsystem: "console"),
    ],
)
