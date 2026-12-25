// Why: application policy belongs with the caller of std.http.
// What: first-party HTTP utilities.
// How: plain Mk over borrowed header fields and reader and writer streams.

const Package = pkg.Package(
    name: "httpkit",
    mk: "0.16",
)
