// Why: the sqlite kit reaches files through Io, which makes crash simulation
// possible but takes no lock that another process sees. Programs that share a
// database between processes need SQLite's own file layer.
//
// What: the sqlitenative kit manifest: SQLite's Windows and Unix file layers,
// compiled from the sqlite kit's amalgamation as an addition to that library.
//
// How: csrc/layer.c includes the amalgamation through a search path that finds
// it beside this kit or in a vendored tree, where the directory carries the
// first eight digits of SHA-256("kit:sqlite"). csrc/include declares only the
// system interfaces the layers use, so no SDK is read and a function that this
// build lacks cannot link to another SQLite on the machine.

const Package = pkg.Package(
    name: "sqlitenative",
    mk: "0.16",
    deps: [pkg.Dep(name: "sqlite", kit: "sqlite")],
    unsafe_modules: ["."],
    c_sources: [
        pkg.CSource(
            path: "csrc/layer.c",
            flags: ["-Icsrc/include", "-I../sqlite/csrc", "-I../sqlite_9161eced/csrc", "-w"],
        ),
        pkg.CSource(path: "csrc/host.c", flags: ["-I../sqlite/csrc", "-I../sqlite_9161eced/csrc"]),
    ],
    links: [
        pkg.Link(
            name: "kernel32.dll",
            kind: "dynamic",
            path: "csrc/kernel32.def",
            target: "x86_64-windows",
        ),
        pkg.Link(
            name: "libc.so.6",
            kind: "dynamic",
            path: "csrc/libc-x86_64.def",
            target: "x86_64-linux",
        ),
        pkg.Link(
            name: "libm.so.6",
            kind: "dynamic",
            path: "csrc/libm-x86_64.def",
            target: "x86_64-linux",
        ),
        pkg.Link(
            name: "libc.so.6",
            kind: "dynamic",
            path: "csrc/libc-aarch64.def",
            target: "aarch64-linux",
        ),
        pkg.Link(
            name: "libm.so.6",
            kind: "dynamic",
            path: "csrc/libm-aarch64.def",
            target: "aarch64-linux",
        ),
    ],
)
