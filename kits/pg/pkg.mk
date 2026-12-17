// Why: provide a production-grade, 100% pure-Mk, zero-unsafe PostgreSQL v3.0
// client kit with TLS, SCRAM-SHA-256, binary codecs, pipelining, COPY,
// LISTEN/NOTIFY, and connection pooling.
//
// What: the pg kit package manifest.
//
// How: pure safe Mk library with zero unsafe_modules and zero C dependencies.

const Package = pkg.Package(
    name: "pg",
    mk: "0.14",
)
