// Why: applications should choose how to interpret configuration and
// which sources to consult independently of the standard library.
//
// What: the config Kit and its toml module.
//
// How: both are safe Mk libraries with no external dependencies.

const Package = pkg.Package(
    name: "config",
    mk: "0.16",
)
