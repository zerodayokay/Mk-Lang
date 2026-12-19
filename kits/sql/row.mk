// Why: the schema, including optional fields, belongs to the consumer.
// Hand-written access by ordinal can silently reinterpret a changed query.
//
// What: Row generates Decode, DecodeCopy and CopyRow on a caller's struct.
//
// How: compare all column labels first. Match the exact cell variants,
// keeping integer conversions lossless. Validate the whole row before
// allocating storage for copies.

/// Generate T.Decode(row), T.DecodeCopy(a, row) and value.CopyRow(a). Use the
/// same names and order as T's exported fields. Supported fields are int,
/// i64, bool, f64, str, []u8 and optionals of these. Use SQL aliases for
/// other column names. Decode borrows the row and never allocates.
/// DecodeCopy duplicates strings and bytes in a. Both reject extra columns.
export Row(g: mut Gen, t: Type) {
    if !Validate(mut g, t) { return }
    EmitRecord(mut g, t, false, quote {}, quote {})
}

Validate(g: mut Gen, t: Type): bool {
    if t.Kind() != TypeKind.Struct {
        g.FailOn(t, "sql.Row requires a struct")
        return false
    }
    fs := t.Fields()
    if fs.Len() == 0 {
        g.FailOn(t, "sql.Row requires at least one column")
        return false
    }
    for f in fs {
        if !f.Exported() {
            g.FailAt(f, "sql.Row requires exported fields")
            return false
        }
        ty := f.Type()
        optional := ty.Kind() == TypeKind.Optional
        elem := if optional { ty.Elem() } else { ty }
        kind := elem.Text()
        if !((elem.Kind() == TypeKind.Scalar &&
            (kind == "int" || kind == "i64" || kind == "bool" ||
                kind == "f64" || kind == "str")) ||
            (elem.Kind() == TypeKind.Slice && kind == "[]u8")) {
            g.FailAt(f, "sql.Row accepts int, i64, bool, f64, str, []u8 or their optionals")
            return false
        }
    }
    return true
}

EmitRecord(g: mut Gen, t: Type, sqlite: bool, stmt_type: Code, value_type: Code) {
    var names := quote {}
    var lit := quote {}
    var copied := quote {}
    var body := g.Block()
    var index := 0
    var borrows := false
    var labels := g.Block()
    for f in t.Fields() {
        ty := f.Type()
        optional := ty.Kind() == TypeKind.Optional
        elem := if optional { ty.Elem() } else { ty }
        kind := elem.Text()
        if index > 0 {
            names = names.Then(quote { , })
            lit = lit.Then(quote { , })
            copied = copied.Then(quote { , })
        }
        name := g.Str(f.Name())
        names = names.Then(name)
        labels.Add(quote {
            if stmt.ColumnName($index) != $name {
                fail sql.Mismatch(problem: sql.Problem.Name, column: $index)
            }
        })
        field := g.Fresh("field")
        v := quote { v }
        var tag := quote { Int }
        var decoded := quote { $v }
        if kind == "str" {
            tag = quote { Text }
        } else if kind == "bool" {
            if sqlite {
                decoded = quote { try sql.SQLiteBool($v, $index) }
            } else {
                tag = quote { Bool }
            }
        } else if kind == "f64" {
            tag = quote { Float }
        } else if kind == "[]u8" {
            tag = if sqlite { quote { Blob } } else { quote { Bytes } }
        } else if kind == "int" {
            decoded = quote { int($v) }
        }
        var missing := quote { fail sql.Mismatch(problem: sql.Problem.Null, column: $index) }
        if optional {
            missing = quote { none }
            decoded = quote { some($decoded) }
        }
        cell := if sqlite { quote { values[$index] } } else { quote { row.cells[$index] } }
        body.Add(quote {
            $field: $ty = match $cell {
                .$tag($v) { $decoded }
                .Null { $missing }
                _ { fail sql.Mismatch(problem: sql.Problem.Type, column: $index) }
            }
        })
        lit = lit.Then(quote { $(f.Name()): $field })
        ref := quote { self.$(f.Name()) }
        var dup := ref
        if kind == "str" || kind == "[]u8" {
            borrows = true
            src := if optional { quote { $v } } else { ref }
            dup = if kind == "str" {
                quote { try a.Dup($src) }
            } else {
                quote { try sql.CopyBytes(a, $src) }
            }
            if optional {
                dup = quote { if $v := $ref { some($dup) } else { none } }
            }
        }
        copied = copied.Then(quote { $(f.Name()): $dup })
        index += 1
    }
    pub := if t.Exported() { quote { export } } else { quote {} }
    if sqlite {
        flow := if borrows { quote { from values } } else { quote {} }
        g.Emit(quote {
            $pub $(t.Name()).FromSQLite(
                stmt: &$stmt_type, values: []$value_type,
            ): sql.Mismatch!$(t.Name()) $flow {
                try sql.CheckWidth($index, stmt.ColumnCount(), values.Len())
                $labels
                $body
                return $(t.Name())($lit)
            }
        })
        return
    }
    loan := if borrows { quote { from row } } else { quote {} }
    own := if borrows { quote { from a } } else { quote {} }
    use_a := if borrows { quote {} } else { quote { _ = a } }
    g.Emit(quote {
        $pub noalloc $(t.Name()).Decode(row: sql.Record): sql.Mismatch!$(t.Name()) $loan {
            try row.Check(&[$names])
            $body
            return $(t.Name())($lit)
        }
        $pub $(t.Name()).DecodeCopy(a: &Arena, row: sql.Record): sql.ReadError!$(t.Name()) $own {
            value := try $(t.Name()).Decode(row)
            return try value.CopyRow(a)
        }
        $pub $(t.Name()).CopyRow(&self, a: &Arena): OutOfMemory!$(t.Name()) $own {
            $use_a
            return $(t.Name())($copied)
        }
    })
}
