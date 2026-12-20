// Why: fetch's package manifest, read by mk build, mk run and mk test.
// What: one console bin rooted at src/main.
// How: use the HTTP Kit for application fields and std for transport.

const Package = pkg.Package(
    name: "fetch",
    bins: [pkg.Bin(
        name: "fetch",
        root: "src/main",
        link_script: "",
        cpu: "",
        subsystem: "console",
    )],
    deps: [pkg.Dep(name: "httpkit", kit: "httpkit")],
    c_sources: [],
    c_imports: [],
    asm_sources: [],
    targets: [],
    unsafe_modules: [],
    links: [],
)
