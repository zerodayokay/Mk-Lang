// Why: imgproc is an image pipeline over PNM files with SIMD kernels.
// What: the package manifest: the imgproc bin rooted at src/main.
// How: src/dispatch is the one unsafe module, as it names the kernels
// compiled for CPU features as function values.

const Package = pkg.Package(
    name: "imgproc",
    bins: [pkg.Bin(name: "imgproc", root: "src/main", subsystem: "console")],
    unsafe_modules: ["src/dispatch"],
)
