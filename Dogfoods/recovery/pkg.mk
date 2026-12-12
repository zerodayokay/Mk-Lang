// Why: build recovery exactly the way an external consumer would.
// What: one console binary, with no dependencies or unsafe modules.
// How: every disk and worker runs against a seeded Sim.

const Package = pkg.Package(
    name: "recovery",
    bins: [pkg.Bin(name: "recovery", root: "src/main", subsystem: "console")],
)
