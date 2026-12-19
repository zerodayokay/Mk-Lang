// Why: chat is built as one package with one console program.
//
// What: The package description: the bin `chat`, rooted at src/main, with no
// dependencies, C sources or unsafe modules.
//
// How: A plain pkg.Package value; the build reads it, nothing runs it.

const Package = pkg.Package(
    name: "chat",
    bins: [pkg.Bin(name: "chat", root: "src/main", subsystem: "console")],
)
