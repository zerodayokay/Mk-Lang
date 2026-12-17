// Why: provide a complete, zero-C, zero-unsafe, pure-Mk internationalization
// kit (ICU4X zero-copy architecture) backed by compiled CLDR 47 + UCA 16 data.
//
// What: the intl package manifest.
//
// How: pure safe Mk library with zero unsafe_modules and zero C dependencies.

const Package = pkg.Package(
    name: "intl",
    mk: "0.14",
)
