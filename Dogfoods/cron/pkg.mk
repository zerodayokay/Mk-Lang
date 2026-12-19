// Why: cron is built by mk like any user package.
//
// What: the package `cron` with two console bins: cron itself (src/main) and
// jobkit (src/jobkit), the helper its crontabs and cases run as jobs.
//
// How: settings use the config Kit. No C sources or unsafe modules.

const Package = pkg.Package(
    name: "cron",
    bins: [
        pkg.Bin(name: "cron", root: "src/main", subsystem: "console"),
        pkg.Bin(name: "jobkit", root: "src/jobkit", subsystem: "console"),
    ],
    deps: [pkg.Dep(name: "config", kit: "config")],
)
