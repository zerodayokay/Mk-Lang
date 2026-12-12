// Why: ledgercheck reconciles a stream without a database or a host CSV parser.
// What: the ledgercheck console program.
// How: the package has one binary and uses only public Mk modules.

const Package = pkg.Package(
    name: "ledgercheck",
    bins: [
        pkg.Bin(name: "ledgercheck", root: "src/main", subsystem: "console"),
    ],
)
