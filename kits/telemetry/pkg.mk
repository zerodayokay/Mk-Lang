// Why: services need bounded metrics without a background process.
// What: first-party telemetry Kit.
// How: declare the series once and export snapshots through a Writer.

const Package = pkg.Package(
    name: "telemetry",
    mk: "0.14",
)
