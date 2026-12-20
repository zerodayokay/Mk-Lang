// Why: pack is built by mk like any user package, so its manifest is the
// whole build description.
//
// What: the package `pack` with one console bin rooted at src/main.
//
// How: the archive Kit handles ordinary tar and ZIP files. The existing
// application format and commands are local modules.

const Package = pkg.Package(
    name: "pack",
    bins: [pkg.Bin(name: "pack", root: "src/main", link_script: "", cpu: "", subsystem: "console")],
    deps: [pkg.Dep(name: "archives", kit: "archive")],
    c_sources: [],
    c_imports: [],
    asm_sources: [],
    targets: [],
    unsafe_modules: [],
    links: [],
)
