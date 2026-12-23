// Why: a program that draws its own surface needs readable text on it, from
// fonts that it did not make and cannot trust.
// What: a TrueType reader, a rasterizer, an atlas and lines of text.
// How: plain Mk over the font's bytes. Only finding the system's own font
// calls the system.

const Package = pkg.Package(
    name: "font",
    mk: "0.14",
    unsafe_modules: ["src/chosen"],
)
