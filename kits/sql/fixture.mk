// Why: equivalent driver fixtures can agree on values and column order
// without sharing query syntax, placeholders or transaction behavior.
//
// What: Fixture, its checked constructor and row access, Record.Compare.
//
// How: borrow row-major cells, checking dimensions once. Compare one
// row at a time. Nothing here constructs SQL from fixture contents.

/// Columns and cells that do not form complete rows.
export error InvalidFixture(width: int, cells: int)

/// Borrowed rectangular data for binding inputs and checking ordered results.
export plain view struct Fixture {
    columns: []str
    cells: []Cell
}

/// Require a nonempty projection and a whole number of rows. Empty
/// results are valid. O(1), no allocation.
export Fixture.New(columns: []str, cells: []Cell): InvalidFixture!Fixture from columns, cells {
    if columns.Len() == 0 || cells.Len() % columns.Len() != 0 {
        fail InvalidFixture(width: columns.Len(), cells: cells.Len())
    }
    return Fixture(columns, cells)
}

/// Number of complete rows.
export Fixture.Len(&self): int {
    return self.cells.Len() / self.columns.Len()
}

/// A borrowed row, or none for negative and past-end indices. O(1).
export Fixture.At(self, index: int): ?Record from self {
    if index < 0 || index >= self.Len() { return none }
    width := self.columns.Len()
    start := index * width
    return some(Record(columns: self.columns, cells: self.cells[start..start + width]))
}

/// Check column count, labels, types and values in order. Null matches
/// null. No implicit conversions. Floating-point values compare with ==.
/// O(columns + bytes), no allocation.
export Record.Compare(&self, actual: Record): Mismatch!void {
    try self.Check(self.columns)
    try actual.Check(self.columns)
    for i, expected in self.cells {
        found := actual.cells[i]
        if !(try Same(expected, found, i)) { fail Mismatch(problem: Problem.Value, column: i) }
    }
}

Same(x: Cell, y: Cell, column: int): Mismatch!bool {
    return match x {
        .Null {
            match y {
                .Null { true }
                _ { fail Mismatch(problem: Problem.Type, column) }
            }
        }
        .Bool(v) {
            match y {
                .Bool(v: b) { v == b }
                _ { fail Mismatch(problem: Problem.Type, column) }
            }
        }
        .Int(v) {
            match y {
                .Int(v: n) { v == n }
                _ { fail Mismatch(problem: Problem.Type, column) }
            }
        }
        .Float(v) {
            match y {
                .Float(v: f) { v == f }
                _ { fail Mismatch(problem: Problem.Type, column) }
            }
        }
        .Text(v) {
            match y {
                .Text(v: s) { v == s }
                _ { fail Mismatch(problem: Problem.Type, column) }
            }
        }
        .Bytes(v) {
            match y {
                .Bytes(v: bytes) { SameBytes(v, bytes) }
                _ { fail Mismatch(problem: Problem.Type, column) }
            }
        }
    }
}

SameBytes(x: []u8, y: []u8): bool {
    if x.Len() != y.Len() { return false }
    for i, b in x {
        if b != y[i] { return false }
    }
    return true
}
