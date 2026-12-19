// Why: a SQLite application can supply its own C build or take the
// bundled Kit. The migration protocol must work with either choice.
//
// What: SQLiteMigrations emits MigrateSQLite for an application's Db type.
//
// How: own one immediate transaction. Check ordered stamps one row at a
// time, prepare the trusted statements individually and bind each stamp.
// Only the application imports SQLite, so sql needs no C sources.

/// The caller already has an open transaction. Its state is untouched.
export error InTransaction

/// A stamp is missing after writing, has the wrong class or size, or a migration
/// name exceeds the SQLite adapter's 4096-byte limit.
export error InvalidStamp(index: int)

/// Cleanup could not restore autocommit. Retire the connection.
export error RollbackFailed

/// SQLite migration errors in addition to the driver's own error set.
export type MigrationError = InTransaction | InvalidStamp | RollbackFailed | Conflict

/// gen sql.SQLiteMigrations(sqlite.Db, sqlite.Error) generates
/// MigrateSQLite(a, io, db, plan). Pass an exclusively held connection.
/// Apply the suffix atomically and return its length. The application owns
/// the migration SQL. Reserve main.mk_migrations for this operation.
/// Verification uses one statement, a row arena and constant-size state.
/// Each migration name must fit in 4096 UTF-8 bytes. A failed commit may
/// require reopening and checking history to learn what took effect.
export SQLiteMigrations(g: mut Gen, db_type: Type, errors: Type) {
    inner := g.Fresh("ApplySQLite")
    verify := g.Fresh("ReadHistory")
    g.Emit(quote {
        export MigrateSQLite(
            a: &Arena, io: Io, db: &$db_type, plan: []sql.Migration,
        ): sql.MigrationError | $errors!int {
            if !db.IsAutocommit() { fail sql.InTransaction }
            history := try sql.History.Start(plan)
            for i, migration in plan {
                if migration.name.Len() > 4096 { fail sql.InvalidStamp(index: i) }
            }
            return $inner(a, io, db, history) else e {
                db.RollbackOpen()
                if !db.IsAutocommit() { fail sql.RollbackFailed }
                fail e
            }
        }

        $inner(
            a: &Arena, io: Io, db: &$db_type, history: sql.History,
        ): sql.MigrationError | $errors!int {
            var scratch := try a.Sub()
            defer scratch.Free()
            try db.BeginImmediate(io)
            try db.Exec(io, "CREATE TABLE IF NOT EXISTS main.mk_migrations(version INTEGER PRIMARY KEY, name TEXT NOT NULL, digest BLOB NOT NULL CHECK(length(digest)=32))")
            pending := try $verify(&scratch, io, db, history)
            for change in pending {
                for text in change.statements {
                    scratch.Reset()
                    var st := try db.PrepareStrict(&scratch, io, text)
                    defer st.Close()
                    for try st.Step(io) {}
                }
                scratch.Reset()
                var put := try db.PrepareStrict(&scratch, io,
                    "INSERT INTO main.mk_migrations(version,name,digest) VALUES (?1,?2,?3)")
                defer put.Close()
                stamp := change.Stamp()
                try put.BindInt(1, stamp.version)
                try put.BindText(2, stamp.name)
                try put.BindBlob(3, &stamp.digest)
                _ = try put.Step(io)
            }
            if pending.Len() != 0 {
                scratch.Reset()
                left := try $verify(&scratch, io, db, history)
                if left.Len() != 0 {
                    fail sql.InvalidStamp(index: history.Remaining().Len() - left.Len())
                }
            }
            try db.Commit(io)
            return pending.Len()
        }

        $verify(
            a: &Arena, io: Io, db: &$db_type, var history: sql.History,
        ): sql.MigrationError | $errors![]sql.Migration from history {
            {
                var q := try db.PrepareStrict(a, io,
                    "SELECT version,name,digest FROM main.mk_migrations ORDER BY version")
                defer q.Close()
                var row := try a.Sub()
                defer row.Free()
                var index := 0
                for {
                    match try q.StepRow(io, &row, 4128) {
                        .Done { break }
                        .TooLarge(..) { fail sql.InvalidStamp(index) }
                        .Row(cols, ..) {
                            if cols.Len() != 3 { fail sql.InvalidStamp(index) }
                            version := match cols[0] {
                                .Int(v) { v }
                                _ { fail sql.InvalidStamp(index) }
                            }
                            name := match cols[1] {
                                .Text(v) { v }
                                _ { fail sql.InvalidStamp(index) }
                            }
                            bytes := match cols[2] {
                                .Blob(v) { v }
                                _ { fail sql.InvalidStamp(index) }
                            }
                            if bytes.Len() != 32 { fail sql.InvalidStamp(index) }
                            var digest: [32]u8 = [0; 32]
                            (mut digest[..]).CopyFrom(bytes)
                            try history.Accept(sql.Stamp(version, name, digest))
                        }
                    }
                    index += 1
                    row.Reset()
                }
            }
            return history.Remaining()
        }
    })
}
