// Why: PostgreSQL speaks rich typed parameters and result rows in both binary
// and text wire formats; callers need ergonomic, type-safe parameter binding
// and scalar row decoding with zero-copy Arena views.
//
// What: PostgreSQL OID constants, Param enum + binary/text encoder, ColDesc,
// ExecTag, Notification, Row, Rows, RowsIter, and scalar Row getters (Bool,
// I16, I32, I64, Int, F32, F64, Str, Bytes + Opt variants). Rich compound
// codecs (Numeric, UUID, Date, Timestamp/Time, Arrays) live in codecs.mk.
//
// How: binary codecs follow PostgreSQL wire layouts (big-endian integers/floats,
// version-1 JSONB, ndim/elem_oid binary arrays) with text fallbacks.

import std.encoding
import std.time

// Standard PostgreSQL built-in type OIDs.
export const OidBool: u32 = 16
export const OidBytea: u32 = 17
export const OidChar: u32 = 18
export const OidName: u32 = 19
export const OidInt8: u32 = 20
export const OidInt2: u32 = 21
export const OidInt4: u32 = 23
export const OidText: u32 = 25
export const OidOid: u32 = 26
export const OidJson: u32 = 114
export const OidFloat4: u32 = 700
export const OidFloat8: u32 = 701
export const OidBpchar: u32 = 1042
export const OidVarchar: u32 = 1043
export const OidDate: u32 = 1082
export const OidTime: u32 = 1083
export const OidTimestamp: u32 = 1114
export const OidTimestamptz: u32 = 1184
export const OidNumeric: u32 = 1700
export const OidUuid: u32 = 2950
export const OidJsonb: u32 = 3802

// Standard PostgreSQL array type OIDs.
export const OidBoolArray: u32 = 1000
export const OidByteaArray: u32 = 1001
export const OidInt4Array: u32 = 1007
export const OidTextArray: u32 = 1009
export const OidVarcharArray: u32 = 1015
export const OidInt8Array: u32 = 1016
export const OidUuidArray: u32 = 2951

/// Seconds between Unix epoch (1970-01-01) and PostgreSQL epoch (2000-01-01).
export const PgEpochUnixSecs: i64 = 946_684_800
// Days between Unix epoch (1970-01-01) and PostgreSQL epoch (2000-01-01).
const PgEpochUnixDays: i64 = 10_957

/// A typed query parameter bound via PostgreSQL Extended Query Protocol.
export enum Param {
    Null
    Bool(v: bool)
    I16(v: i16)
    I32(v: i32)
    I64(v: i64)
    Int(v: int)
    F32(v: f32)
    F64(v: f64)
    Str(v: str)
    Bytes(v: []u8)
    Uuid(v: [16]u8)
    Json(v: str)
    Jsonb(v: str)
    Date(days: i32)
    TimestampUs(us: i64)
    TimestamptzUs(us: i64)
    Numeric(text: str)
    I32Array(v: []i32)
    I64Array(v: []i64)
    StrArray(v: []str)
}

/// Converts a std.time.Time to a TimestamptzUs Param (microsecond resolution).
export Param.Time(t: time.Time): Param {
    return Param.TimestamptzUs(us: TimeToPgUs(t))
}

/// Empty parameter slice for parameterless Query / Exec calls (`&NoParams`).
export const NoParams: [0]Param = []

/// Metadata describing one result column from a RowDescription ('T') message.
export struct ColDesc {
    export name: str
    export table_oid: u32
    export attr_num: i16
    export type_oid: u32
    export type_size: i16
    export type_mod: i32
    /// 0 for text wire format, 1 for binary wire format.
    export format: i16
}

/// Command completion tag returned by Exec / ExecSimple / CopyIn.Finish.
export struct ExecTag {
    /// Raw PostgreSQL command tag (e.g., "INSERT 0 1", "UPDATE 3", "CREATE TABLE").
    export tag: str
    /// Parsed affected row count when present, else 0.
    export rows_affected: i64
}

/// An asynchronous PostgreSQL LISTEN/NOTIFY notification.
export struct Notification {
    export pid: i32
    export channel: str
    export payload: str
}

// ParseExecTag parses the trailing integer row count from a CommandComplete tag.
ParseExecTag(tag: str): ExecTag {
    var rows: i64 = 0
    b := tag.AsBytes()
    var last_sp := -1
    for i in 0..b.Len() {
        if b[i] == b' ' {
            last_sp = i
        }
    }
    if last_sp >= 0 && last_sp + 1 < b.Len() {
        n := tag[last_sp + 1..].ParseInt() else { -1 }
        if n >= 0 {
            rows = n
        }
    }
    return ExecTag(tag, rows_affected: rows)
}

// ParamOid returns the PostgreSQL OID advertised during Parse for p.
ParamOid(p: &Param): u32 {
    return match p {
        .Null { 0 }
        .Bool(..) { OidBool }
        .I16(..) { OidInt2 }
        .I32(..) { OidInt4 }
        .I64(..) { OidInt8 }
        .Int(..) { OidInt8 }
        .F32(..) { OidFloat4 }
        .F64(..) { OidFloat8 }
        .Str(..) { OidText }
        .Bytes(..) { OidBytea }
        .Uuid(..) { OidUuid }
        .Json(..) { OidJson }
        .Jsonb(..) { OidJsonb }
        .Date(..) { OidDate }
        .TimestampUs(..) { OidTimestamp }
        .TimestamptzUs(..) { OidTimestamptz }
        .Numeric(..) { OidNumeric }
        .I32Array(..) { OidInt4Array }
        .I64Array(..) { OidInt8Array }
        .StrArray(..) { OidTextArray }
    }
}

// ParamFormat returns 1 for binary-encoded params and 0 for text-encoded params.
ParamFormat(p: &Param): i16 {
    return match p {
        .Null { 0 }
        .Str(..) { 0 }
        .Json(..) { 0 }
        .Numeric(..) { 0 }
        _ { 1 }
    }
}

// PreferBinaryResult reports whether pg has a native binary decoder for oid.
PreferBinaryResult(oid: u32): i16 {
    if oid == OidBool || oid == OidBytea || oid == OidInt2 || oid == OidInt4 || oid == OidInt8 || oid == OidOid || oid == OidFloat4 || oid == OidFloat8 || oid == OidText || oid == OidVarchar || oid == OidBpchar || oid == OidName || oid == OidJson || oid == OidJsonb || oid == OidUuid || oid == OidDate || oid == OidTimestamp || oid == OidTimestamptz || oid == OidNumeric || oid == OidInt4Array || oid == OidInt8Array || oid == OidTextArray || oid == OidVarcharArray {
        return 1
    }
    return 0
}

// EncodeParam appends the 4-byte length prefix and encoded payload of p to buf.
EncodeParam(buf: mut HeapList[u8], a: &Alloc, p: &Param): Error!void {
    match p {
        .Null {
            try PushBe32(buf, a, 0xFFFF_FFFF)
        }
        .Bool(v) {
            try PushBe32(buf, a, 1)
            try buf.Push(a, if *v { 1 } else { 0 })
        }
        .I16(v) {
            try PushBe32(buf, a, 2)
            try PushBe16(buf, a, Trunc[u16](*v))
        }
        .I32(v) {
            try PushBe32(buf, a, 4)
            try PushBe32(buf, a, Trunc[u32](*v))
        }
        .I64(v) {
            try PushBe32(buf, a, 8)
            try PushBe64(buf, a, Trunc[u64](*v))
        }
        .Int(v) {
            try PushBe32(buf, a, 8)
            try PushBe64(buf, a, Trunc[u64](i64(*v)))
        }
        .F32(v) {
            try PushBe32(buf, a, 4)
            try PushBe32(buf, a, (*v).Bits())
        }
        .F64(v) {
            try PushBe32(buf, a, 8)
            try PushBe64(buf, a, (*v).Bits())
        }
        .Str(v) {
            b := (*v).AsBytes()
            try PushBe32(buf, a, Trunc[u32](b.Len()))
            try buf.Extend(a, b)
        }
        .Bytes(v) {
            try PushBe32(buf, a, Trunc[u32]((*v).Len()))
            try buf.Extend(a, *v)
        }
        .Uuid(v) {
            try PushBe32(buf, a, 16)
            try buf.Extend(a, v)
        }
        .Json(v) {
            b := (*v).AsBytes()
            try PushBe32(buf, a, Trunc[u32](b.Len()))
            try buf.Extend(a, b)
        }
        .Jsonb(v) {
            b := (*v).AsBytes()
            try PushBe32(buf, a, Trunc[u32](b.Len() + 1))
            try buf.Push(a, 1)
            try buf.Extend(a, b)
        }
        .Date(days) {
            try PushBe32(buf, a, 4)
            try PushBe32(buf, a, Trunc[u32](*days))
        }
        .TimestampUs(us) {
            try PushBe32(buf, a, 8)
            try PushBe64(buf, a, Trunc[u64](*us))
        }
        .TimestamptzUs(us) {
            try PushBe32(buf, a, 8)
            try PushBe64(buf, a, Trunc[u64](*us))
        }
        .Numeric(text) {
            b := (*text).AsBytes()
            try PushBe32(buf, a, Trunc[u32](b.Len()))
            try buf.Extend(a, b)
        }
        .I32Array(v) {
            arr := *v
            if arr.Len() == 0 {
                try PushBe32(buf, a, 12)
                try PushBe32(buf, a, 0)
                try PushBe32(buf, a, 0)
                try PushBe32(buf, a, OidInt4)
            } else {
                total := 20 + arr.Len() * 8
                try PushBe32(buf, a, Trunc[u32](total))
                try PushBe32(buf, a, 1)
                try PushBe32(buf, a, 0)
                try PushBe32(buf, a, OidInt4)
                try PushBe32(buf, a, Trunc[u32](arr.Len()))
                try PushBe32(buf, a, 1)
                for x in arr {
                    try PushBe32(buf, a, 4)
                    try PushBe32(buf, a, Trunc[u32](x))
                }
            }
        }
        .I64Array(v) {
            arr := *v
            if arr.Len() == 0 {
                try PushBe32(buf, a, 12)
                try PushBe32(buf, a, 0)
                try PushBe32(buf, a, 0)
                try PushBe32(buf, a, OidInt8)
            } else {
                total := 20 + arr.Len() * 12
                try PushBe32(buf, a, Trunc[u32](total))
                try PushBe32(buf, a, 1)
                try PushBe32(buf, a, 0)
                try PushBe32(buf, a, OidInt8)
                try PushBe32(buf, a, Trunc[u32](arr.Len()))
                try PushBe32(buf, a, 1)
                for x in arr {
                    try PushBe32(buf, a, 8)
                    try PushBe64(buf, a, Trunc[u64](x))
                }
            }
        }
        .StrArray(v) {
            arr := *v
            if arr.Len() == 0 {
                try PushBe32(buf, a, 12)
                try PushBe32(buf, a, 0)
                try PushBe32(buf, a, 0)
                try PushBe32(buf, a, OidText)
            } else {
                var total := 20
                for s in arr {
                    total += 4 + s.Len()
                }
                try PushBe32(buf, a, Trunc[u32](total))
                try PushBe32(buf, a, 1)
                try PushBe32(buf, a, 0)
                try PushBe32(buf, a, OidText)
                try PushBe32(buf, a, Trunc[u32](arr.Len()))
                try PushBe32(buf, a, 1)
                for s in arr {
                    b := s.AsBytes()
                    try PushBe32(buf, a, Trunc[u32](b.Len()))
                    try buf.Extend(a, b)
                }
            }
        }
    }
}

/// One decoded result row borrowing its column descriptors and cell bytes from an Arena.
export plain view struct Row {
    cols: []ColDesc
    cells: []?[]u8
}

/// A full query result set allocated in the caller's Arena.
export plain view struct Rows {
    cols: []ColDesc
    cells: []?[]u8
    num_rows: int
    tag: ExecTag
}

/// Forward iterator over Rows yielding each Row in order.
export view struct RowsIter {
    rows: &Rows
    index: int
}

/// Returns the number of rows in the result set.
export Rows.Len(&self): int {
    return self.num_rows
}

/// Reports whether the result set has zero rows.
export Rows.IsEmpty(&self): bool {
    return self.num_rows == 0
}

/// Returns the column descriptors for this result set.
export Rows.Cols(&self): []ColDesc from self {
    return self.cols
}

/// Returns the CommandComplete ExecTag for this query.
export Rows.Tag(&self): ExecTag from self {
    return self.tag
}

/// Returns row i (0 <= i < Len()). Panics if out of range.
export Rows.Row(&self, i: int): Row from self {
    Assert(i >= 0 && i < self.num_rows)
    ncols := self.cols.Len()
    start := i * ncols
    return Row(cols: self.cols, cells: self.cells[start..start + ncols])
}

/// Returns an iterator over all rows in this result set (`for row in rows.Iter()`).
export Rows.Iter(&self): RowsIter from self {
    return RowsIter(rows: self, index: 0)
}

/// Yields the next Row or none when exhausted.
export RowsIter.Next(mut self): ?Row from self.rows {
    if self.index >= self.rows.num_rows {
        return none
    }
    r := self.rows.Row(self.index)
    self.index += 1
    return some(r)
}

/// Returns the number of columns in the row.
export Row.Len(&self): int {
    return self.cols.Len()
}

/// Returns the column descriptors of the row.
export Row.Cols(self): []ColDesc from self {
    return self.cols
}

/// Finds the first column index matching name, or none.
export Row.ColIndex(&self, name: str): ?int {
    for i, c in self.cols {
        if c.name == name {
            return some(i)
        }
    }
    return none
}

/// Reports whether column col is SQL NULL (or out of range).
export Row.IsNull(&self, col: int): bool {
    if col < 0 || col >= self.cells.Len() {
        return true
    }
    return self.cells[col].IsNone()
}

/// Returns the raw wire bytes of column col, or none if NULL.
export Row.Raw(self, col: int): ?[]u8 from self {
    if col < 0 || col >= self.cells.Len() {
        return none
    }
    return self.cells[col]
}

// ColOid returns the column's OID or 0 when col is out of range.
Row.ColOid(&self, col: int): u32 {
    if col < 0 || col >= self.cols.Len() {
        return 0
    }
    return self.cols[col].type_oid
}

// GetField extracts (desc, raw) when col is in range and non-NULL, else none.
Row.GetField(self, col: int): ?(desc: ColDesc, raw: []u8) from self {
    if col < 0 || col >= self.cols.Len() || col >= self.cells.Len() {
        return none
    }
    raw := self.cells[col] else return none
    return some((desc: self.cols[col], raw))
}

/// Decodes a boolean column (binary or text 't'/'f').
export Row.Bool(&self, col: int): Error!bool {
    (desc, raw) := self.GetField(col) else fail TypeMismatch(
        col,
        oid: self.ColOid(col),
        want: "bool",
    )
    if desc.format == 1 {
        if raw.Len() != 1 {
            fail TypeMismatch(col, oid: desc.type_oid, want: "bool")
        }
        return raw[0] != 0
    }
    s := str.From(raw) else fail TypeMismatch(col, oid: desc.type_oid, want: "bool")
    if s == "t" || s == "true" || s == "1" || s == "y" || s == "yes" {
        return true
    }
    if s == "f" || s == "false" || s == "0" || s == "n" || s == "no" {
        return false
    }
    fail TypeMismatch(col, oid: desc.type_oid, want: "bool")
}

/// Decodes a nullable boolean column.
export Row.BoolOpt(&self, col: int): Error!?bool {
    if self.IsNull(col) {
        return none
    }
    return some(try self.Bool(col))
}

/// Decodes an int2 (i16) column (binary or text).
export Row.I16(&self, col: int): Error!i16 {
    (desc, raw) := self.GetField(col) else fail TypeMismatch(
        col,
        oid: self.ColOid(col),
        want: "i16",
    )
    if desc.format == 1 {
        if raw.Len() != 2 {
            fail TypeMismatch(col, oid: desc.type_oid, want: "i16")
        }
        return GetBeI16(raw, 0)
    }
    s := str.From(raw) else fail TypeMismatch(col, oid: desc.type_oid, want: "i16")
    v := s.ParseInt() else fail TypeMismatch(col, oid: desc.type_oid, want: "i16")
    if v < -32768 || v > 32767 {
        fail TypeMismatch(col, oid: desc.type_oid, want: "i16")
    }
    return Trunc[i16](v)
}

/// Decodes a nullable i16 column.
export Row.I16Opt(&self, col: int): Error!?i16 {
    if self.IsNull(col) {
        return none
    }
    return some(try self.I16(col))
}

/// Decodes an int4/int2/oid (i32) column (binary or text).
/// Fails with TypeMismatch if an unsigned oid exceeds i32::MAX (>= 2^31).
export Row.I32(&self, col: int): Error!i32 {
    (desc, raw) := self.GetField(col) else fail TypeMismatch(
        col,
        oid: self.ColOid(col),
        want: "i32",
    )
    if desc.format == 1 {
        if raw.Len() == 4 {
            if desc.type_oid == OidOid {
                u := GetBe32(raw, 0)
                if u > 0x7FFF_FFFF {
                    fail TypeMismatch(col, oid: desc.type_oid, want: "i32")
                }
                return Trunc[i32](u)
            }
            return GetBeI32(raw, 0)
        }
        if raw.Len() == 2 {
            return i32(GetBeI16(raw, 0))
        }
        fail TypeMismatch(col, oid: desc.type_oid, want: "i32")
    }
    s := str.From(raw) else fail TypeMismatch(col, oid: desc.type_oid, want: "i32")
    v := s.ParseInt() else fail TypeMismatch(col, oid: desc.type_oid, want: "i32")
    if v < -2_147_483_648 || v > 2_147_483_647 {
        fail TypeMismatch(col, oid: desc.type_oid, want: "i32")
    }
    return Trunc[i32](v)
}

/// Decodes a nullable i32 column.
export Row.I32Opt(&self, col: int): Error!?i32 {
    if self.IsNull(col) {
        return none
    }
    return some(try self.I32(col))
}

/// Decodes an int8/int4/int2/oid (i64) column (binary or text).
export Row.I64(&self, col: int): Error!i64 {
    (desc, raw) := self.GetField(col) else fail TypeMismatch(
        col,
        oid: self.ColOid(col),
        want: "i64",
    )
    if desc.format == 1 {
        if raw.Len() == 8 {
            return GetBeI64(raw, 0)
        }
        if raw.Len() == 4 {
            if desc.type_oid == OidOid {
                return i64(GetBe32(raw, 0))
            }
            return i64(GetBeI32(raw, 0))
        }
        if raw.Len() == 2 {
            return i64(GetBeI16(raw, 0))
        }
        fail TypeMismatch(col, oid: desc.type_oid, want: "i64")
    }
    s := str.From(raw) else fail TypeMismatch(col, oid: desc.type_oid, want: "i64")
    return s.ParseInt() else fail TypeMismatch(col, oid: desc.type_oid, want: "i64")
}

/// Decodes a nullable i64 column.
export Row.I64Opt(&self, col: int): Error!?i64 {
    if self.IsNull(col) {
        return none
    }
    return some(try self.I64(col))
}

/// Decodes an integer column as Mk int.
export Row.Int(&self, col: int): Error!int {
    return int(try self.I64(col))
}

/// Decodes a nullable integer column as Mk ?int.
export Row.IntOpt(&self, col: int): Error!?int {
    if self.IsNull(col) {
        return none
    }
    return some(try self.Int(col))
}

/// Decodes a float4 (f32) column (binary or text).
export Row.F32(&self, col: int): Error!f32 {
    (desc, raw) := self.GetField(col) else fail TypeMismatch(
        col,
        oid: self.ColOid(col),
        want: "f32",
    )
    if desc.format == 1 {
        if raw.Len() != 4 {
            fail TypeMismatch(col, oid: desc.type_oid, want: "f32")
        }
        return f32.FromBits(GetBe32(raw, 0))
    }
    s := str.From(raw) else fail TypeMismatch(col, oid: desc.type_oid, want: "f32")
    v := s.ParseFloat() else fail TypeMismatch(col, oid: desc.type_oid, want: "f32")
    return Cast[f32](v)
}

/// Decodes a nullable f32 column.
export Row.F32Opt(&self, col: int): Error!?f32 {
    if self.IsNull(col) {
        return none
    }
    return some(try self.F32(col))
}

/// Decodes a float8/float4 (f64) column (binary or text).
export Row.F64(&self, col: int): Error!f64 {
    (desc, raw) := self.GetField(col) else fail TypeMismatch(
        col,
        oid: self.ColOid(col),
        want: "f64",
    )
    if desc.format == 1 {
        if raw.Len() == 8 {
            return f64.FromBits(GetBe64(raw, 0))
        }
        if raw.Len() == 4 {
            return f64(f32.FromBits(GetBe32(raw, 0)))
        }
        fail TypeMismatch(col, oid: desc.type_oid, want: "f64")
    }
    s := str.From(raw) else fail TypeMismatch(col, oid: desc.type_oid, want: "f64")
    return s.ParseFloat() else fail TypeMismatch(col, oid: desc.type_oid, want: "f64")
}

/// Decodes a nullable f64 column.
export Row.F64Opt(&self, col: int): Error!?f64 {
    if self.IsNull(col) {
        return none
    }
    return some(try self.F64(col))
}

/// Decodes a text/varchar/json/jsonb/name/bpchar column zero-copy as str.
/// Automatically strips PostgreSQL binary JSONB version byte (0x01).
export Row.Str(self, col: int): Error!str from self {
    (desc, raw) := self.GetField(col) else fail TypeMismatch(
        col,
        oid: self.ColOid(col),
        want: "str",
    )
    if desc.format == 1 && desc.type_oid == OidJsonb {
        if raw.Len() < 1 || raw[0] != 1 {
            fail TypeMismatch(col, oid: desc.type_oid, want: "jsonb")
        }
        return str.From(raw[1..]) else fail TypeMismatch(col, oid: desc.type_oid, want: "jsonb")
    }
    return str.From(raw) else fail TypeMismatch(col, oid: desc.type_oid, want: "str")
}

/// Decodes a nullable string column zero-copy.
export Row.StrOpt(self, col: int): Error!?str from self {
    if self.IsNull(col) {
        return none
    }
    return some(try self.Str(col))
}

/// Decodes a bytea column (binary zero-copy, or text `\x...` hex / escape decoded into a).
export Row.Bytes(self, a: &Arena, col: int): Error![]u8 from self, a {
    (desc, raw) := self.GetField(col) else fail TypeMismatch(
        col,
        oid: self.ColOid(col),
        want: "bytes",
    )
    if desc.format == 1 {
        return raw
    }
    if raw.Len() >= 2 && raw[0] == b'\\' && raw[1] == b'x' {
        hex_str := str.From(raw[2..]) else fail TypeMismatch(col, oid: desc.type_oid, want: "bytes")
        return encoding.HexDecode(a, hex_str) else e {
            match e {
                OutOfMemory { fail OutOfMemory }
                _ { fail TypeMismatch(col, oid: desc.type_oid, want: "bytes") }
            }
        }
    }
    var out := List[u8].New(a)
    var i := 0
    for i < raw.Len() {
        if raw[i] == b'\\' {
            if i + 1 < raw.Len() && raw[i + 1] == b'\\' {
                try out.Push(b'\\')
                i += 2
            } else if i + 3 < raw.Len() && raw[i + 1] >= b'0' && raw[i + 1] <= b'3' && raw[i + 2] >= b'0' && raw[i + 2] <= b'7' && raw[i + 3] >= b'0' && raw[i + 3] <= b'7' {
                v := ((raw[i + 1] - b'0') << 6) | ((raw[i + 2] - b'0') << 3) | (raw[i + 3] - b'0')
                try out.Push(v)
                i += 4
            } else {
                fail TypeMismatch(col, oid: desc.type_oid, want: "bytes")
            }
        } else {
            try out.Push(raw[i])
            i += 1
        }
    }
    return out.Done()[..]
}

/// Decodes a nullable bytea column.
export Row.BytesOpt(self, a: &Arena, col: int): Error!?[]u8 from self, a {
    if self.IsNull(col) {
        return none
    }
    return some(try self.Bytes(a, col))
}
