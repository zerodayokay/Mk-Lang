// Why: reading a row column by column (ColumnType, then Int, Str, ...) takes the connection lock once per call,
// and with it a task lookup, so a 20-row, 5-column result spends more time in lock and unlock than in SQLite.
//
// Also, Int, Float, Str and Blob convert whatever they find and give 0 or "" for a NULL, so a damaged or
// foreign file reads as plausible data.
//
// What: ColumnValue, Stmt.RowBytes and Stmt.ReadRow, which read the whole current row under one lock, and
// RowStep and Stmt.StepRow, which step to the next row and read it under one hold of the lock. ExactInt,
// ExactFloat, ExactStr and ExactBlob read one column and fail unless it holds that storage class (WrongType).
//
// How: both hold the connection lock (as the per-column readers do) for one pass over the row's columns.
// ReadRow copies text and blobs into the caller's arena, so its values outlive the next Step; RowBytes lets a
// caller that bounds what it keeps count a row before copying it. Text that is not UTF-8 reads as "", as Str
// gives it. The exact readers look at the storage class and take the value under the same hold of the lock.

import c.sqlite3
import std.raw
import std.runtime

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
    g := self.HoldDb()
    total := RowBytesLocked(self.s)
    g.Unlock()
    return total
}

// RowBytesLocked is RowBytes' pass over the columns of s; the caller holds the connection lock.
RowBytesLocked(s: *sqlite3.Sqlite3Stmt): int {
    var total := 0
    unsafe "s is a live statement of a Db whose lock the caller holds" {
        n := sqlite3.sqlite3_column_count(s)
        for c in 0..n {
            kind := sqlite3.sqlite3_column_type(s, c)
            if kind == ColText || kind == ColBlob {
                total += int(sqlite3.sqlite3_column_bytes(s, c))
            }
        }
    }
    return total
}

/// What Stmt.StepRow found: the statement is done; a row, read (its columns, and the bytes of its text and
/// blobs, as RowBytes counts them); or a row whose text and blobs passed the caller's bound, not read.
export enum RowStep {
    Done
    Row(cols: []ColumnValue, bytes: int)
    TooLarge(bytes: int)
}

/// Step, RowBytes and ReadRow under one hold of the connection lock: steps the statement to its next row and,
/// when the row's text and blobs take at most max_bytes, copies it into a as ReadRow does. A caller that reads
/// every row so (a query's result, bounded) takes the lock once a row instead of once a call. Fails as Step
/// does, and with OutOfMemory when a runs out; after TooLarge the row is still current. O(columns + bytes)
/// plus the step.
export Stmt.StepRow(mut self, io: Io, a: &Arena, max_bytes: int): Error!RowStep from a {
    g := try self.LockDb(io)
    args := StepJobArgs(io, db_addr: raw.Addr(self.db), s_addr: raw.Addr(self.s), rc: 0)
    WatchArm(self.db, io)
    res := runtime.Blocking(io, args, StepJob) else e {
        WatchDisarm(self.db)
        g.Unlock()
        fail e
    }
    WatchDisarm(self.db)
    if res.rc == sqlite3.SqliteDone {
        g.Unlock()
        return RowStep.Done
    }
    if res.rc != sqlite3.SqliteRow {
        g.Unlock()
        fail Fail(res.rc)
    }
    n := RowBytesLocked(self.s)
    if n > max_bytes {
        g.Unlock()
        return RowStep.TooLarge(bytes: n)
    }
    cols := ReadRowLocked(a, self.s) else {
        g.Unlock()
        fail OutOfMemory
    }
    g.Unlock()
    return RowStep.Row(cols, bytes: n)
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
    // Reserve once before copying any text or blob. Interleaving those
    // allocations with list growth would strand the old buffers in a.
    unsafe "s is a live statement of a Db whose lock the caller holds; each column's bytes stay valid until the next Step" {
        n := sqlite3.sqlite3_column_count(s)
        var out := try List[ColumnValue].WithCapacity(a, int(n))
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
        return out.Done()[..]
    }
}

// CopyColumnText copies n bytes at p into a as text: "" for none, or for bytes that are not UTF-8.
CopyColumnText(a: &Arena, p: *u8, n: i32): OutOfMemory!str from a {
    if raw.IsNull(p) || n <= 0 {
        return ""
    }
    unsafe "p holds n bytes of the current row, valid until the next Step" {
        s := str.From(raw.Slice(p, int(n))) else return ""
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

/// Column col of the current row holds a value of storage class got, not the want that an exact read asked
/// for. A NULL is got: Null.
export error WrongType(col: int, want: ValueKind, got: ValueKind)

// ExactCell is one column's value as the storage class it has: num for Int, real for Float, n bytes at p for
// Text and Blob.
struct ExactCell {
    num: i64
    real: f64
    p: *u8
    n: i32
    rc: i32
}

// Stmt.Exact reads column col when its storage class is want. The bytes at p stay valid until the next Step,
// Reset or Close.
Stmt.Exact(&self, col: int, want: ValueKind): Error|WrongType!ExactCell {
    var out := ExactCell(num: 0, real: 0.0, p: raw.Null[u8](), n: 0, rc: sqlite3.SqliteOk)
    var got := ValueKind.Null
    g := self.HoldDb()
    unsafe "self.db is live by the loan and its connection lock is held" {
        cols := int(sqlite3.sqlite3_data_count(self.s))
        if cols == 0 {
            out.rc = CodeMisuse
        } else if col < 0 || col >= cols {
            out.rc = CodeRange
        } else {
            c := Trunc[i32](col)
            got = KindOf(sqlite3.sqlite3_column_type(self.s, c))
            if got == want {
                match want {
                    .Int { out.num = sqlite3.sqlite3_column_int64(self.s, c) }
                    .Float { out.real = sqlite3.sqlite3_column_double(self.s, c) }
                    .Text {
                        out.p = sqlite3.sqlite3_column_text(self.s, c)
                        out.n = sqlite3.sqlite3_column_bytes(self.s, c)
                        // SQLite gives a pointer even for no bytes, except when its conversion ran out of memory.
                        if raw.IsNull(out.p) {
                            out.rc = CodeNoMem
                        }
                    }
                    .Blob {
                        out.p = sqlite3_column_blob(self.s, c)
                        out.n = sqlite3.sqlite3_column_bytes(self.s, c)
                        if raw.IsNull(out.p) && out.n > 0 {
                            out.rc = CodeNoMem
                        }
                    }
                    .Null {}
                }
            }
        }
    }
    g.Unlock()
    if out.rc != sqlite3.SqliteOk {
        fail Fail(out.rc)
    }
    if got != want {
        fail WrongType(col, want, got)
    }
    return out
}

/// Column col (from 0) of the current row, which must hold an integer. Fails with WrongType for a NULL and any
/// other storage class, Misuse when no row is current, and Sqlite(25) for a col out of range. A column that may
/// be NULL is asked with IsNull first. O(1).
export Stmt.ExactInt(&self, col: int): Error|WrongType!i64 {
    return (try self.Exact(col, ValueKind.Int)).num
}

/// Column col of the current row, which must hold a floating-point number. An integer is WrongType too: SQLite
/// gives one back only from a column without REAL affinity. SQLite stores -0.0 in a REAL column as 0, so it reads
/// back as +0.0. Otherwise fails as ExactInt does. O(1).
export Stmt.ExactFloat(&self, col: int): Error|WrongType!f64 {
    return (try self.Exact(col, ValueKind.Float)).real
}

/// Column col of the current row, which must hold text. The result borrows the Stmt as Str's does. Fails with
/// Utf8Error for bytes that are not UTF-8, OutOfMemory when SQLite cannot convert a UTF-16 database's text, and
/// otherwise as ExactInt does. O(len).
export Stmt.ExactStr(&self, col: int): Error|WrongType|Utf8Error!str from self {
    cell := try self.Exact(col, ValueKind.Text)
    if cell.n <= 0 {
        return ""
    }
    unsafe "p holds n bytes until the next Step, Reset or Close, all of which take self mut" {
        return try str.From(raw.Slice(cell.p, int(cell.n)))
    }
}

/// Column col of the current row, which must hold a blob. The result borrows the Stmt as Blob's does, and is
/// empty only for a blob of no bytes. Otherwise fails as ExactInt does. O(1) after SQLite expands a zeroblob.
export Stmt.ExactBlob(&self, col: int): Error|WrongType![]u8 from self {
    cell := try self.Exact(col, ValueKind.Blob)
    if cell.n <= 0 {
        return "".AsBytes()
    }
    unsafe "p holds n bytes until the next Step, Reset or Close, all of which take self mut" {
        return raw.Slice(cell.p, int(cell.n))
    }
}
