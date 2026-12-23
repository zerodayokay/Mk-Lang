// Why: a program that draws its own surface needs text from an installed kit.
// What: an offline client of the font Kit.
// How: declare the dependency directly and check a relocated copy.

const Package = pkg.Package(
    name: "font_client",
    mk: "0.14",
    deps: [pkg.Dep(name: "font", kit: "font")],
)
