// Why: programs need a stream format independent of their storage backend.
// What: the archive Kit.
// How: safe Mk over standard readers, writers, compression and files.

const Package = pkg.Package(
    name: "archive",
    mk: "0.16",
)
