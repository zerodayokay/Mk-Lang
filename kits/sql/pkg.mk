// Why: database clients need typed projections and repeatable migrations.
// What: the sql Kit.
// How: a safe Mk library, independent of the database driver.

const Package = pkg.Package(
    name: "sql",
    mk: "0.14",
)
