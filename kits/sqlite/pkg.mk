// Why: packages that embed SQLite should not have to vendor the C amalgamation,
// configure compiler flags, or declare C imports in their own manifests.
//
// What: the sqlite kit package manifest compiling the SQLite amalgamation with
// multi-thread WAL support (SQLITE_THREADSAFE=2) and Mk's Io-routed VFS.
//
// How: declares csrc/sqlite3.c and the c.sqlite3 header binding with zero
// unsafe Mk modules in the kit itself.

const Package = pkg.Package(
    name: "sqlite",
    mk: "0.9",
    c_sources: [
        pkg.CSource(
            path: "csrc/sqlite3.c",
            flags: [
                "-DSQLITE_OS_OTHER=1",
                "-DSQLITE_THREADSAFE=2",
                "-DSQLITE_OMIT_LOCALTIME",
                "-DSQLITE_DEFAULT_MEMSTATUS=0",
                "-DSQLITE_TEMP_STORE=3",
                "-DSQLITE_WITHOUT_MSIZE",
                "-DSQLITE_DISABLE_INTRINSIC",
                "-DSQLITE_OMIT_SEH",
                "-DSQLITE_ENABLE_FTS5",
            ],
        ),
    ],
    c_imports: [
        pkg.CImport(name: "sqlite3", headers: ["csrc/sqlite3.h"], defines: [], macros: [], vendor: true),
    ],
    unsafe_modules: [],
)
