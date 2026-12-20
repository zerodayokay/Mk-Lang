// Why: CPU rays and GPU transforms need a common coordinate convention.
// What: double precision geometry and single precision raster operations.
// How: use plain values and caller-owned buffers throughout.

const Package = pkg.Package(
    name: "geometry",
    mk: "0.14",
)
