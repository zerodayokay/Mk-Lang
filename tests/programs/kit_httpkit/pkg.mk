// Why: the form decoder must work without a checkout.
// What: an offline client of the httpkit Kit.
// How: declare the dependency directly and check a relocated copy.

const Package = pkg.Package(
    name: "httpkit_client",
    mk: "0.14",
    deps: [pkg.Dep(name: "httpkit", kit: "httpkit")],
)
