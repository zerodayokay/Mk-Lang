// Why: provide cross-platform sandboxing primitives for browser/JS isolate
// and worker containment: seccomp-bpf and Landlock on Linux, Job Objects,
// Restricted Tokens, Process Mitigation Policies and AppContainers on
// Windows, and Seatbelt on macOS.
//
// What: the sandbox kit package manifest selecting OS backends cleanly.
//
// How: target-selected unsafe platform modules behind a pure safe builder API.

const Package = pkg.Package(
    name: "sandbox",
    mk: "0.14",
    targets: [
        pkg.Select(
            os: "windows",
            modules: [
                pkg.Module(name: "plat", dir: "src/plat/windows"),
                pkg.Module(name: "confine", dir: "src/confine/windows"),
            ],
        ),
        pkg.Select(
            os: "linux",
            modules: [
                pkg.Module(name: "plat", dir: "src/plat/linux"),
                pkg.Module(name: "confine", dir: "src/confine/other"),
            ],
        ),
        pkg.Select(
            os: "macos",
            modules: [
                pkg.Module(name: "plat", dir: "src/plat/macos"),
                pkg.Module(name: "confine", dir: "src/confine/other"),
            ],
        ),
    ],
    unsafe_modules: [
        "src/plat/windows",
        "src/plat/linux",
        "src/plat/macos",
        "src/confine/windows",
    ],
)
