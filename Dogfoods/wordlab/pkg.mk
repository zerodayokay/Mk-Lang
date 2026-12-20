// Why: inspect a sequence of changes to fixed-width registers.
// What: the wordlab console program.
// How: all commands run locally with bounded input.

const Package = pkg.Package(
    name: "wordlab",
    targets: [
        pkg.Select(os: "windows", modules: [pkg.Module(name: "plat", dir: "src/plat/windows")]),
        pkg.Select(os: "linux", modules: [pkg.Module(name: "plat", dir: "src/plat/linux")]),
        pkg.Select(os: "macos", modules: [pkg.Module(name: "plat", dir: "src/plat/macos")]),
    ],
    // The guide generator seals its private lookup table with Gen.Seal.
    unsafe_modules: ["src/guide", "src/host", "src/plat/windows", "src/plat/linux"],
    bins: [
        pkg.Bin(name: "wordlab", root: "src/main", subsystem: "console"),
    ],
)
