// Why: provide a production-grade, 100% pure-Mk Redis client kit supporting
// both RESP2 and RESP3 over TCP, Unix sockets, and TLS with zero unsafe code.
//
// What: the redis package manifest for Mk 0.14.
//
// How: pure safe Mk library with zero unsafe_modules and zero C sources.

const Package = pkg.Package(
    name: "redis",
    mk: "0.14",
)
