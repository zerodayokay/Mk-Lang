// Why: a database that several processes open needs the operating system's file
// locks, and one that must survive power loss needs its flushes. The sqlite
// kit's default layer gives the first only inside one process.
//
// What: Open, OpenReadOnly and OpenExisting, which return the sqlite kit's own
// Db over SQLite's native file layer, and Register for the layer's name.
//
// How: the C side adds the layer to the sqlite kit's library once. Everything
// after the open is the sqlite kit's typed API.

import sqlite

/// The name the layer is registered under, for sqlite.OpenVfs.
export const Vfs: str = "native"

// SQLITE_OK (sqlite3.h).
const Ok: i32 = 0

extern mk_sqlite_native_register(): i32

/// Adds SQLite's native file layer to the program's SQLite under the name Vfs.
/// The opens below already do this. Call it before passing Vfs to
/// sqlite.OpenVfs yourself. Fails with OutOfMemory or with SQLite's
/// initialization error. O(1) after the first call.
export Register(): sqlite.Error!void {
    try sqlite.Initialize()
    var rc: i32 = 0
    unsafe "SQLite is initialized. The call holds SQLite's own mutex and keeps no pointer" {
        rc = mk_sqlite_native_register()
    }
    if rc != Ok {
        fail OutOfMemory
    }
}

/// Opens the database at path for reading and writing through SQLite's own
/// file layer, and creates it when missing. Fails as sqlite.OpenVfs does.
export Open(a: &Arena, io: Io, path: str): sqlite.Error!sqlite.Db {
    try Register()
    return try sqlite.OpenVfs(a, io, path, sqlite.Access.Create, Vfs)
}

/// Opens an existing database for reading and writing. Fails with Sqlite(14)
/// when the file does not exist, and otherwise as Open does.
export OpenExisting(a: &Arena, io: Io, path: str): sqlite.Error!sqlite.Db {
    try Register()
    return try sqlite.OpenVfs(a, io, path, sqlite.Access.ReadWrite, Vfs)
}

/// Opens an existing database for reading. No statement on the connection can
/// write the file. Fails as OpenExisting does.
export OpenReadOnly(a: &Arena, io: Io, path: str): sqlite.Error!sqlite.Db {
    try Register()
    return try sqlite.OpenVfs(a, io, path, sqlite.Access.ReadOnly, Vfs)
}
