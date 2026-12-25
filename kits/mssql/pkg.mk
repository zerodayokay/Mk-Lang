// Why: provide a pure-Mk SQL Server TDS 7.4 / 8.0 client kit with zero C
// dependencies and localized OS-specific FFI only for Windows Named Pipes and
// SSPI integrated authentication.
//
// What: the mssql kit package manifest selecting Windows or portable stub
// platform modules cleanly across targets.
//
// How: uses target-selected plat modules with unsafe_modules restricted solely
// to src/plat/windows so all core TDS, TLS, and pooling code stays 100% safe.

const Package = pkg.Package(
    name: "mssql",
    mk: "0.16",
    targets: [
        pkg.Select(os: "windows", modules: [pkg.Module(name: "plat", dir: "src/plat/windows")]),
        pkg.Select(os: "linux", modules: [pkg.Module(name: "plat", dir: "src/plat/other")]),
        pkg.Select(os: "macos", modules: [pkg.Module(name: "plat", dir: "src/plat/other")]),
    ],
    unsafe_modules: ["src/plat/windows"],
)
