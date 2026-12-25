// Why: provide an ECMA-262 compliant regular expression engine as a first-party kit
// operating cleanly over both WTF-8 strings and UTF-16 code units.
//
// What: the ecmaregex package manifest.
//
// How: pure safe Mk library with zero unsafe blocks or platform dependencies.

const Package = pkg.Package(
    name: "ecmaregex",
    mk: "0.16",
)
