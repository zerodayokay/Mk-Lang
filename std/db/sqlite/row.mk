// Why: reading a row column by column (ColumnType, then Int, Str, ...) takes the connection lock once per call,
// and with it a task lookup, so a 20-row, 5-column result spends more time in lock and unlock than in SQLite.
//
// What: ColumnValue, Stmt.RowBytes and Stmt.ReadRow, which read the whole current row under one lock.
//
// How: both hold the connection lock (as the per-column readers do) for one pass over the row's columns.
// ReadRow copies text and blobs into the caller's arena, so its values outlive the next Step; RowBytes lets a
// caller that bounds what it keeps count a row before copying it. Text that is not UTF-8 reads as "", as Str
// gives it.

import c.sqlite3
import std.raw

/// One column of a row, as ReadRow copies it.
export enum ColumnValue {
    Null
    Int(v: i64)
    Float(v: f64)
    Text(v: str)
    Blob(v: []u8)
}

/// The bytes of text and blob in the current row (what ReadRow would copy). O(columns) under one lock.
export Stmt.RowBytes(&self): int {
    var total := 0
    g := self.HoldDb()
    unsafe "self.db is live by the loan and its lock is held" {
        n := sqlite3.sqlite3_column_count(self.s)
        for c in 0..n {
            kind := sqlite3.sqlite3_column_type(self.s, c)
            if kind == ColText || kind == ColBlob {
                total += int(sqlite3.sqlite3_column_bytes(self.s, c))
            }
        }
    }
    g.Unlock()
    return total
}

/// Every column of the current row, text and blobs copied into a. A row is the same as ColumnType followed by
/// Int, Float, Str or Blob for each column would read it, under one lock. Fails with OutOfMemory when a runs
/// out. O(columns + bytes).
export Stmt.ReadRow(&self, a: &Arena): OutOfMemory![]ColumnValue from a {
    g := self.HoldDb()
    out := ReadRowLocked(a, self.s) else {
        g.Unlock()
        fail OutOfMemory
    }
    g.Unlock()
    return out
}

// ReadRowLocked is ReadRow's pass over the columns of s; the caller holds the connection lock.
ReadRowLocked(a: &Arena, s: *sqlite3.Sqlite3Stmt): OutOfMemory![]ColumnValue from a {
    var out := List[ColumnValue].New(a)
    unsafe "s is a live statement of a Db whose lock the caller holds; each column's bytes stay valid until the next Step" {
        n := sqlite3.sqlite3_column_count(s)
        for c in 0..n {
            kind := sqlite3.sqlite3_column_type(s, c)
            if kind == ColInt {
                try out.Push(ColumnValue.Int(v: sqlite3.sqlite3_column_int64(s, c)))
            } else if kind == ColFloat {
                try out.Push(ColumnValue.Float(v: sqlite3.sqlite3_column_double(s, c)))
            } else if kind == ColText {
                p := sqlite3.sqlite3_column_text(s, c)
                t := try CopyColumnText(a, p, sqlite3.sqlite3_column_bytes(s, c))
                try out.Push(ColumnValue.Text(v: t))
            } else if kind == ColBlob {
                p := sqlite3_column_blob(s, c)
                b := try CopyColumnBlob(a, p, sqlite3.sqlite3_column_bytes(s, c))
                try out.Push(ColumnValue.Blob(v: b))
            } else {
                try out.Push(ColumnValue.Null)
            }
        }
    }
    return out.Done()[..]
}

// CopyColumnText copies n bytes at p into a as text: "" for none, or for bytes that are not UTF-8.
CopyColumnText(a: &Arena, p: *u8, n: i32): OutOfMemory!str from a {
    if raw.IsNull(p) || n <= 0 {
        return ""
    }
    unsafe "p holds n bytes of the current row, valid until the next Step" {
        s := str.From(raw.Slice(p, int(n))) else {
            return ""
        }
        return try a.Dup(s)
    }
}

// CopyColumnBlob copies n bytes at p into a.
CopyColumnBlob(a: &Arena, p: *u8, n: i32): OutOfMemory![]u8 from a {
    var out := List[u8].New(a)
    if raw.IsNull(p) || n <= 0 {
        return out.Done()[..]
    }
    unsafe "p holds n bytes of the current row, valid until the next Step" {
        try out.Extend(raw.Slice(p, int(n)))
    }
    return out.Done()[..]
}
