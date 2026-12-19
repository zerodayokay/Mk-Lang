// Why: assembling temporary Cell arrays repeats the same conversions on
// every row. PostgreSQL, SQL Server and SQLite already decode their types.
//
// What: SQLiteRow, PgRow and MssqlRow generate opt-in driver adapters.
//
// How: emit only the selected driver's calls into a module that imports it.
// The sql Kit itself has no C or database dependencies. Check lengths and
// exact labels before checking NULL or calling any typed getter.

/// gen sql.SQLiteRow(T, sqlite.Stmt, sqlite.ColumnValue).
/// T.FromSQLite(stmt, values) takes the active statement and the columns
/// returned by StepRow or ReadRow. Use either the Kit or std.db.sqlite.
/// The result borrows only values. O(columns + name bytes)
/// with one SQLite metadata query per column, no application allocation.
export SQLiteRow(g: mut Gen, t: Type, stmt: Type, value: Type) {
    if !Validate(mut g, t) { return }
    EmitRecord(mut g, t, true, stmt.Name(), value.Name())
}

/// Decode SQLite's integer representation of a boolean without treating
/// other integers as true. No allocation.
export SQLiteBool(v: i64, column: int): Mismatch!bool {
    if v != 0 && v != 1 { fail Mismatch(problem: Problem.Type, column) }
    return v == 1
}

/// gen sql.PgRow(T, pg.Row, pg.Error).
/// T.FromPg(a, row) uses pg's typed getters after checking the PostgreSQL
/// type identifiers. Import pg. Names, type and nullability are checked in
/// O(columns + decoded bytes). The result can borrow row, and text-format
/// bytea may also use a. Getter errors remain pg errors.
export PgRow(g: mut Gen, t: Type, row_type: Type, errors: Type) {
    if !Validate(mut g, t) { return }
    ServerRow(mut g, t, row_type, errors, true)
}

/// gen sql.MssqlRow(T, mssql.Row, mssql.Error).
/// T.FromMssql(row) uses mssql's typed getters after checking the projection.
/// Import mssql. The result borrows row for strings and bytes. No additional
/// allocation. Getter errors remain mssql errors.
export MssqlRow(g: mut Gen, t: Type, row_type: Type, errors: Type) {
    if !Validate(mut g, t) { return }
    ServerRow(mut g, t, row_type, errors, false)
}

ServerRow(g: mut Gen, t: Type, row_type: Type, errors: Type, postgres: bool) {
    var labels := g.Block()
    var body := g.Block()
    var lit := quote {}
    var index := 0
    var borrows := false
    var bytea := false
    for f in t.Fields() {
        ty := f.Type()
        optional := ty.Kind() == TypeKind.Optional
        elem := if optional { ty.Elem() } else { ty }
        kind := elem.Text()
        name := g.Str(f.Name())
        labels.Add(quote {
            if columns[$index].name != $name {
                fail sql.Mismatch(problem: sql.Problem.Name, column: $index)
            }
        })
        if postgres {
            var want := quote { Integer }
            if kind == "bool" { want = quote { Bool } }
            if kind == "str" { want = quote { Text } }
            if kind == "f64" { want = quote { Float } }
            if kind == "[]u8" { want = quote { Bytes } }
            labels.Add(quote {
                match columns[$index].Scalar() {
                    .$want {}
                    _ { fail sql.Mismatch(problem: sql.Problem.Type, column: $index) }
                }
            })
        }
        var getter := quote { try row.I64($index) }
        if kind == "int" {
            getter = quote { try row.Int($index) }
        } else if kind == "bool" {
            getter = quote { try row.Bool($index) }
        } else if kind == "f64" {
            getter = quote { try row.F64($index) }
        } else if kind == "str" {
            getter = quote { try row.Str($index) }
            borrows = true
        } else if kind == "[]u8" {
            borrows = true
            bytea = postgres
            getter = if postgres {
                quote { try row.Bytes(a, $index) }
            } else {
                quote { try row.Bytes($index) }
            }
        }
        var missing := quote { fail sql.Mismatch(problem: sql.Problem.Null, column: $index) }
        if optional {
            missing = quote { none }
            getter = quote { some($getter) }
        }
        field := g.Fresh("column")
        body.Add(quote {
            $field: $ty = if row.IsNull($index) { $missing } else { $getter }
        })
        if index > 0 { lit = lit.Then(quote { , }) }
        lit = lit.Then(quote { $(f.Name()): $field })
        index += 1
    }
    pub := if t.Exported() { quote { export } } else { quote {} }
    var loan := if borrows { quote { from row } } else { quote {} }
    if postgres {
        if bytea { loan = quote { from a, row } }
        use_a := if bytea { quote {} } else { quote { _ = a } }
        g.Emit(quote {
            $pub $(t.Name()).FromPg(a: &Arena, row: $row_type): sql.Mismatch | $errors!$(t.Name()) $loan {
                $use_a
                columns := row.Cols()
                try sql.CheckWidth($index, columns.Len(), row.Len())
                $labels
                $body
                return $(t.Name())($lit)
            }
        })
    } else {
        g.Emit(quote {
            $pub $(t.Name()).FromMssql(row: $row_type): sql.Mismatch | $errors!$(t.Name()) $loan {
                columns := row.cols
                try sql.CheckWidth($index, columns.Len(), row.Len())
                $labels
                $body
                return $(t.Name())($lit)
            }
        })
    }
}
