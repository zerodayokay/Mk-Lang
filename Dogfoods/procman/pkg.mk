// Why: procman is built by mk like any user package.
//
// What: the package `procman` with one console bin rooted at src/main.
//
// How: settings use the config Kit. No C sources or unsafe modules.

const Package = pkg.Package(
    name: "procman",
    bins: [pkg.Bin(
        name: "procman",
        root: "src/main",
        subsystem: "console",
    )],
    deps: [pkg.Dep(name: "config", kit: "config")],
)
