// Why: a missing column must not read as a nullable column, and a
// result with different labels should fail before a caller uses it.
//
// What: Cell, Record, Mismatch and explicit copies of variable-size data.
//
// How: the driver decodes wire types. A Record borrows a projection and
// its cells. Generated decoders check column names in declaration order.

/// Shared scalar values. Use the driver's own types for richer values.
/// Text and Bytes borrow their input.
export enum Cell {
    Null
    Bool(v: bool)
    Int(v: i64)
    Float(v: f64)
    Text(v: str)
    Bytes(v: []u8)
}

/// A row backed by driver or application storage. Columns and cells
/// describe the same projection in the same order.
export struct Record {
    export columns: []str
    export cells: []Cell
}

/// Why the row did not match a projection or fixture.
export enum Problem {
    Width
    Name
    Null
    Type
    Value
}

/// A zero-based column, or the first missing or excess slot for Width.
/// The diagnostic never retains the result row.
export error Mismatch(problem: Problem, column: int)

/// A copied decode can fail to allocate after successful validation.
export type ReadError = Mismatch | OutOfMemory

/// Reports a short explanation without including the result data.
export Problem.Message(self): str {
    return match self {
        .Width { "unexpected number of columns or values" }
        .Name { "column name or order does not match" }
        .Null { "null in a required column" }
        .Type { "unexpected column type" }
        .Value { "value differs from fixture" }
    }
}

impl Format for Problem {
    Format(&self, w: mut Writer): WriteError!void {
        try w.Str(self.Message())
    }
}

/// Check exact count and order before reading any field. O(columns plus
/// name bytes), no allocation. Extra result columns are errors too.
export noalloc Record.Check(&self, names: []str): Mismatch!void {
    try CheckWidth(names.Len(), self.columns.Len(), self.cells.Len())
    for i, name in names {
        if self.columns[i] != name {
            fail Mismatch(problem: Problem.Name, column: i)
        }
    }
}

/// Copy bytes into the result arena before advancing a cursor.
export CopyBytes(a: &Arena, bytes: []u8): OutOfMemory![]u8 from a {
    dst := try a.BytesUninit(bytes.Len())
    dst.CopyFrom(bytes)
    return dst[..]
}

/// Validate label and value counts before reading a driver result. O(1).
export noalloc CheckWidth(width: int, columns: int, cells: int): Mismatch!void {
    if width < 0 || columns != width || cells != width {
        var at := width
        if columns < at { at = columns }
        if cells < at { at = cells }
        fail Mismatch(problem: Problem.Width, column: at)
    }
}
