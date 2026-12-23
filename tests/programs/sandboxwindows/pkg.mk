// kits/sandbox on a live Windows kernel: a program in an AppContainer tries
// to reach what it was not given and to pass each of its bounds, and a
// program outside succeeds at the same attempts. The app module calls
// Windows directly, so it is in unsafe_modules. sandboxwindows.cases beside
// this directory runs it on x86_64-windows only.
const Package = pkg.Package(
    name: "sandboxwindows",
    bins: [pkg.Bin(name: "sandboxwindows", root: "app", subsystem: "console")],
    deps: [pkg.Dep(name: "sandbox", kit: "sandbox")],
    unsafe_modules: ["app"],
    replace: [pkg.Dep(name: "kit:sandbox", path: "../../../kits/sandbox")],
)
