// Why: SQL Server uses distinctive wire representations (mixed-endian GUIDs,
// 128-bit sign-magnitude decimals, 0001-01-01 dates, UTC-stored datetimeoffset,
// high-word-first money) that must map cleanly and losslessly to idiomatic Mk
// parameters, typed values, and ergonomic Row/Rows/ResultSet accessors.
//
// What: TDS type ID constants, SqlDate, SqlTime, SqlDateTime2, SqlDateTimeOffset,
// Param, NamedParam, Value, Column, Row, ResultSet, Rows, ExecResult, ServerInfo,
// ReturnParam, ProcResult, plus SwapUuidEndian, FormatUuid, ParseUuid, decimal
// 128-bit base-10 codec, calendar day conversions, and Windows-1252 fallback.
//
// How: pure safe Mk with zero unsafe, schoolbook 128-bit decimal arithmetic,
// Howard Hinnant's proleptic Gregorian day algorithms, and strict TypeMismatch
// checking on Row accessors.

// TDS 7.4 data type IDs (MS-TDS 2.2.5.4).
const TdsNull: u8 = 0x1F
const TdsImage: u8 = 0x22
const TdsText: u8 = 0x23
const TdsGuid: u8 = 0x24
const TdsVarBinLegacy: u8 = 0x25
const TdsIntN: u8 = 0x26
const TdsVarCharLegacy: u8 = 0x27
const TdsDate: u8 = 0x28
const TdsTime: u8 = 0x29
const TdsDateTime2: u8 = 0x2A
const TdsDateTimeOffset: u8 = 0x2B
const TdsBinLegacy: u8 = 0x2D
const TdsCharLegacy: u8 = 0x2F
const TdsInt1: u8 = 0x30
const TdsBit: u8 = 0x32
const TdsInt2: u8 = 0x34
const TdsDecimalLegacy: u8 = 0x37
const TdsInt4: u8 = 0x38
const TdsDateTime4: u8 = 0x3A
const TdsFlt4: u8 = 0x3B
const TdsMoney: u8 = 0x3C
const TdsDateTime: u8 = 0x3D
const TdsFlt8: u8 = 0x3E
const TdsNumericLegacy: u8 = 0x3F
const TdsSsVariant: u8 = 0x62
const TdsNText: u8 = 0x63
const TdsBitN: u8 = 0x68
const TdsDecimalN: u8 = 0x6A
const TdsNumericN: u8 = 0x6C
const TdsFltN: u8 = 0x6D
const TdsMoneyN: u8 = 0x6E
const TdsDateTimeN: u8 = 0x6F
const TdsMoney4: u8 = 0x7A
const TdsInt8: u8 = 0x7F
const TdsBigVarBin: u8 = 0xA5
const TdsBigVarChar: u8 = 0xA7
const TdsBigBin: u8 = 0xAD
const TdsBigChar: u8 = 0xAF
const TdsNVarChar: u8 = 0xE7
const TdsNChar: u8 = 0xEF
const TdsXml: u8 = 0xF1

// Days from 0001-01-01 to 1970-01-01 (proleptic Gregorian).
const Days0001To1970: i64 = 719_162
// Days from 1900-01-01 to 1970-01-01.
const Days1900To1970: i64 = 25_567

/// SQL Server DATE value (0001-01-01 through 9999-12-31).
export struct SqlDate {
    export year: i32
    export month: u8
    export day: u8
}

/// SQL Server TIME(scale) value (00:00:00.0000000 .. 23:59:59.9999999).
export struct SqlTime {
    export hour: u8
    export minute: u8
    export second: u8
    export nanos: u32
    export scale: u8
}

/// SQL Server DATETIME2 / DATETIME / SMALLDATETIME civil timestamp.
export struct SqlDateTime2 {
    export year: i32
    export month: u8
    export day: u8
    export hour: u8
    export minute: u8
    export second: u8
    export nanos: u32
    export scale: u8
}

/// SQL Server DATETIMEOFFSET civil local wall time with signed UTC offset in minutes.
export struct SqlDateTimeOffset {
    export year: i32
    export month: u8
    export day: u8
    export hour: u8
    export minute: u8
    export second: u8
    export nanos: u32
    export scale: u8
    export offset_minutes: i16
}

/// Typed parameter passed to Conn.Exec / Conn.Query (`sp_executesql` RPC).
export enum Param {
    /// SQL NULL (declared as NVARCHAR(1) NULL, implicitly convertible to standard types).
    Null
    /// SQL NULL typed as VARBINARY(MAX) (for binary columns where SQL Server forbids NVARCHAR->VARBINARY).
    NullBytes
    /// BIT parameter.
    Bool(v: bool)
    /// SMALLINT parameter.
    I16(v: i16)
    /// INT parameter.
    I32(v: i32)
    /// BIGINT parameter.
    I64(v: i64)
    /// BIGINT parameter from Mk int.
    Int(v: int)
    /// REAL (32-bit float) parameter.
    F32(v: f32)
    /// FLOAT (64-bit float) parameter.
    F64(v: f64)
    /// NVARCHAR(4000) or NVARCHAR(MAX) PLP UTF-16LE parameter.
    Str(v: str)
    /// VARBINARY(8000) or VARBINARY(MAX) PLP parameter.
    Bytes(v: []u8)
    /// UNIQUEIDENTIFIER parameter in standard RFC 4122 big-endian byte order.
    Uuid(v: [16]u8)
    /// Lossless DECIMAL(p, s) parameter parsed from exact base-10 string (e.g. "-123.45").
    Decimal(v: str)
    /// DATE parameter.
    Date(v: SqlDate)
    /// DATETIME2 parameter.
    DateTime2(v: SqlDateTime2)
    /// DATETIMEOFFSET parameter (converted to UTC + offset_minutes on wire).
    DateTimeOffset(v: SqlDateTimeOffset)
}

/// Named stored-procedure parameter (input or OUTPUT) for Conn.CallProc.
export struct NamedParam {
    /// Parameter name (leading '@' added automatically if omitted).
    export name: str
    /// Parameter value and SQL type.
    export value: Param
    /// Set true for SQL Server OUTPUT (fByRefValue) parameters.
    export output: bool
}

/// Decoded column value returned inside a Row or ReturnParam.
export enum Value {
    Null
    Bool(v: bool)
    U8(v: u8)
    I16(v: i16)
    I32(v: i32)
    I64(v: i64)
    F32(v: f32)
    F64(v: f64)
    Decimal(v: str)
    Str(v: str)
    Bytes(v: []u8)
    Uuid(v: [16]u8)
    Date(v: SqlDate)
    Time(v: SqlTime)
    DateTime2(v: SqlDateTime2)
    DateTimeOffset(v: SqlDateTimeOffset)
}

/// Column metadata parsed from a TDS COLMETADATA (0x81) token.
export struct Column {
    export name: str
    export tds_type: u8
    export nullable: bool
    export max_len: int
    export precision: u8
    export scale: u8
    export is_plp: bool
    collation: [5]u8
}

/// One decoded row borrowing its column metadata and values from the query arena.
export struct Row {
    export cols: []Column
    export values: []Value
}

/// One result set (columns, rows, and row count) from a query or procedure.
export struct ResultSet {
    export cols: []Column
    export rows: []Row
    export rows_affected: i64
}

/// Informational message reported by SQL Server via a TDS INFO (0xAB) token.
export struct ServerInfo {
    export number: i32
    export state: u8
    export class: u8
    export message: str
    export server: str
    export proc: str
    export line: i32
}

/// Result of a non-query statement (Exec / ExecBatch).
export struct ExecResult {
    export rows_affected: i64
    export info: []ServerInfo
}

/// Output parameter value decoded from a TDS RETURNVALUE (0xAC) token.
export struct ReturnParam {
    export ordinal: u16
    export name: str
    export status: u8
    export value: Value
}

const EmptyCols: [0]Column = []
const EmptyRows: [0]Row = []

/// Empty parameter slice for parameterless Query / Exec calls (`&NoParams`).
export const NoParams: [0]Param = []

/// Cursor over one or more ResultSets returned by Query / QueryMulti / CallProc.
export plain view struct Rows {
    results: []ResultSet
    set_idx: int
    row_idx: int
    total_affected: i64
    info: []ServerInfo
}

/// Complete result of a stored procedure call (Conn.CallProc).
export struct ProcResult {
    export return_status: ?i32
    export output_params: []ReturnParam
    export rows: Rows
    export rows_affected: i64
    export info: []ServerInfo
}

// --- Rows cursor methods ---

/// Returns the column descriptors of the current result set.
export Rows.Cols(self): []Column from self {
    if self.set_idx >= self.results.Len() {
        return &EmptyCols
    }
    return self.results[self.set_idx].cols
}

/// Returns the number of rows in the current result set.
export Rows.Len(&self): int {
    if self.set_idx >= self.results.Len() {
        return 0
    }
    return self.results[self.set_idx].rows.Len()
}

/// Returns all rows of the current result set as a slice.
export Rows.All(self): []Row from self {
    if self.set_idx >= self.results.Len() {
        return &EmptyRows
    }
    return self.results[self.set_idx].rows
}

/// Advances to and returns the next row in the current result set, or none.
export Rows.Next(mut self): ?Row from self {
    if self.set_idx >= self.results.Len() {
        return none
    }
    rs := self.results[self.set_idx]
    if self.row_idx >= rs.rows.Len() {
        return none
    }
    r := rs.rows[self.row_idx]
    self.row_idx += 1
    return some(r)
}

/// Advances the cursor to the next result set in a multi-result query.
export Rows.NextResult(mut self): bool {
    if self.set_idx + 1 >= self.results.Len() {
        return false
    }
    self.set_idx += 1
    self.row_idx = 0
    return true
}

/// Returns all result sets captured from the response.
export Rows.ResultSets(self): []ResultSet from self {
    return self.results
}

/// Returns the affected row count reported by SQL Server.
export Rows.RowsAffected(&self): i64 {
    if self.set_idx < self.results.Len() && self.results[self.set_idx].rows_affected > 0 {
        return self.results[self.set_idx].rows_affected
    }
    return self.total_affected
}

/// Returns any INFO (0xAB) messages received with this response.
export Rows.Info(self): []ServerInfo from self {
    return self.info
}

// --- Row typed accessors ---

/// Number of columns in this row.
export Row.Len(&self): int {
    return self.values.Len()
}

/// Finds a column index by name (exact match first, then ASCII case-insensitive).
export Row.ColIndex(&self, name: str): ?int {
    for i in 0..self.cols.Len() {
        if self.cols[i].name == name {
            return some(i)
        }
    }
    for i in 0..self.cols.Len() {
        if EqAsciiFold(self.cols[i].name, name) {
            return some(i)
        }
    }
    return none
}

RowColType(r: &Row, col: int): u8 {
    if col >= 0 && col < r.cols.Len() {
        return r.cols[col].tds_type
    }
    return 0
}

RowInBounds(r: &Row, col: int): bool {
    return col >= 0 && col < r.values.Len()
}

/// Reports whether column col is SQL NULL (or out of bounds).
export Row.IsNull(&self, col: int): bool {
    if !RowInBounds(self, col) {
        return true
    }
    return match self.values[col] {
        .Null { true }
        _ { false }
    }
}

/// Returns the raw Value enum at column col.
export Row.Value(self, col: int): Error!Value from self {
    if !RowInBounds(&self, col) {
        fail TypeMismatch(col, tds_type: 0, want: "Value")
    }
    return self.values[col]
}

/// Reads column col as bool (BIT).
export Row.Bool(&self, col: int): Error!bool {
    if !RowInBounds(self, col) {
        fail TypeMismatch(col, tds_type: 0, want: "bool")
    }
    return match self.values[col] {
        .Bool(v) { v }
        _ { fail TypeMismatch(col, tds_type: RowColType(self, col), want: "bool") }
    }
}

/// Reads nullable column col as ?bool.
export Row.BoolOpt(&self, col: int): Error!?bool {
    if !RowInBounds(self, col) {
        fail TypeMismatch(col, tds_type: 0, want: "?bool")
    }
    if self.IsNull(col) {
        return none
    }
    return some(try self.Bool(col))
}

/// Reads column col as i16 (widening TINYINT/U8 safely).
export Row.I16(&self, col: int): Error!i16 {
    if !RowInBounds(self, col) {
        fail TypeMismatch(col, tds_type: 0, want: "i16")
    }
    return match self.values[col] {
        .I16(v) { v }
        .U8(v) { i16(v) }
        _ { fail TypeMismatch(col, tds_type: RowColType(self, col), want: "i16") }
    }
}

/// Reads nullable column col as ?i16.
export Row.I16Opt(&self, col: int): Error!?i16 {
    if !RowInBounds(self, col) {
        fail TypeMismatch(col, tds_type: 0, want: "?i16")
    }
    if self.IsNull(col) {
        return none
    }
    return some(try self.I16(col))
}

/// Reads column col as i32 (widening TINYINT/SMALLINT safely).
export Row.I32(&self, col: int): Error!i32 {
    if !RowInBounds(self, col) {
        fail TypeMismatch(col, tds_type: 0, want: "i32")
    }
    return match self.values[col] {
        .I32(v) { v }
        .I16(v) { i32(v) }
        .U8(v) { i32(v) }
        _ { fail TypeMismatch(col, tds_type: RowColType(self, col), want: "i32") }
    }
}

/// Reads nullable column col as ?i32.
export Row.I32Opt(&self, col: int): Error!?i32 {
    if !RowInBounds(self, col) {
        fail TypeMismatch(col, tds_type: 0, want: "?i32")
    }
    if self.IsNull(col) {
        return none
    }
    return some(try self.I32(col))
}

/// Reads column col as i64 (widening TINYINT/SMALLINT/INT safely).
export Row.I64(&self, col: int): Error!i64 {
    if !RowInBounds(self, col) {
        fail TypeMismatch(col, tds_type: 0, want: "i64")
    }
    return match self.values[col] {
        .I64(v) { v }
        .I32(v) { i64(v) }
        .I16(v) { i64(v) }
        .U8(v) { i64(v) }
        _ { fail TypeMismatch(col, tds_type: RowColType(self, col), want: "i64") }
    }
}

/// Reads nullable column col as ?i64.
export Row.I64Opt(&self, col: int): Error!?i64 {
    if !RowInBounds(self, col) {
        fail TypeMismatch(col, tds_type: 0, want: "?i64")
    }
    if self.IsNull(col) {
        return none
    }
    return some(try self.I64(col))
}

/// Reads column col as int (widening integer SQL types safely).
export Row.Int(&self, col: int): Error!int {
    v := try self.I64(col)
    return int(v)
}

/// Reads nullable column col as ?int.
export Row.IntOpt(&self, col: int): Error!?int {
    if !RowInBounds(self, col) {
        fail TypeMismatch(col, tds_type: 0, want: "?int")
    }
    if self.IsNull(col) {
        return none
    }
    return some(try self.Int(col))
}

/// Reads column col as f32 (REAL).
export Row.F32(&self, col: int): Error!f32 {
    if !RowInBounds(self, col) {
        fail TypeMismatch(col, tds_type: 0, want: "f32")
    }
    return match self.values[col] {
        .F32(v) { v }
        _ { fail TypeMismatch(col, tds_type: RowColType(self, col), want: "f32") }
    }
}

/// Reads nullable column col as ?f32.
export Row.F32Opt(&self, col: int): Error!?f32 {
    if !RowInBounds(self, col) {
        fail TypeMismatch(col, tds_type: 0, want: "?f32")
    }
    if self.IsNull(col) {
        return none
    }
    return some(try self.F32(col))
}

/// Reads column col as f64 (widening REAL/f32 safely).
export Row.F64(&self, col: int): Error!f64 {
    if !RowInBounds(self, col) {
        fail TypeMismatch(col, tds_type: 0, want: "f64")
    }
    return match self.values[col] {
        .F64(v) { v }
        .F32(v) { f64(v) }
        _ { fail TypeMismatch(col, tds_type: RowColType(self, col), want: "f64") }
    }
}

/// Reads nullable column col as ?f64.
export Row.F64Opt(&self, col: int): Error!?f64 {
    if !RowInBounds(self, col) {
        fail TypeMismatch(col, tds_type: 0, want: "?f64")
    }
    if self.IsNull(col) {
        return none
    }
    return some(try self.F64(col))
}

/// Reads column col as str (NVARCHAR/NCHAR/VARCHAR/CHAR/XML/TEXT).
export Row.Str(self, col: int): Error!str from self {
    if !RowInBounds(&self, col) {
        fail TypeMismatch(col, tds_type: 0, want: "str")
    }
    return match self.values[col] {
        .Str(v) { v }
        _ { fail TypeMismatch(col, tds_type: RowColType(&self, col), want: "str") }
    }
}

/// Reads nullable column col as ?str.
export Row.StrOpt(self, col: int): Error!?str from self {
    if !RowInBounds(&self, col) {
        fail TypeMismatch(col, tds_type: 0, want: "?str")
    }
    if self.IsNull(col) {
        return none
    }
    return some(try self.Str(col))
}

/// Reads column col as exact base-10 Decimal string (DECIMAL/NUMERIC/MONEY/SMALLMONEY).
export Row.Decimal(self, col: int): Error!str from self {
    if !RowInBounds(&self, col) {
        fail TypeMismatch(col, tds_type: 0, want: "Decimal")
    }
    return match self.values[col] {
        .Decimal(v) { v }
        _ { fail TypeMismatch(col, tds_type: RowColType(&self, col), want: "Decimal") }
    }
}

/// Reads nullable column col as ?str Decimal.
export Row.DecimalOpt(self, col: int): Error!?str from self {
    if !RowInBounds(&self, col) {
        fail TypeMismatch(col, tds_type: 0, want: "?Decimal")
    }
    if self.IsNull(col) {
        return none
    }
    return some(try self.Decimal(col))
}

/// Reads column col as raw bytes (VARBINARY/BINARY/IMAGE).
export Row.Bytes(self, col: int): Error![]u8 from self {
    if !RowInBounds(&self, col) {
        fail TypeMismatch(col, tds_type: 0, want: "[]u8")
    }
    return match self.values[col] {
        .Bytes(v) { v }
        _ { fail TypeMismatch(col, tds_type: RowColType(&self, col), want: "[]u8") }
    }
}

/// Reads nullable column col as ?[]u8.
export Row.BytesOpt(self, col: int): Error!?[]u8 from self {
    if !RowInBounds(&self, col) {
        fail TypeMismatch(col, tds_type: 0, want: "?[]u8")
    }
    if self.IsNull(col) {
        return none
    }
    return some(try self.Bytes(col))
}

/// Reads column col as RFC 4122 big-endian [16]u8 UUID.
export Row.Uuid(&self, col: int): Error![16]u8 {
    if !RowInBounds(self, col) {
        fail TypeMismatch(col, tds_type: 0, want: "Uuid")
    }
    return match self.values[col] {
        .Uuid(v) { v }
        _ { fail TypeMismatch(col, tds_type: RowColType(self, col), want: "Uuid") }
    }
}

/// Reads nullable column col as ?[16]u8 UUID.
export Row.UuidOpt(&self, col: int): Error!?[16]u8 {
    if !RowInBounds(self, col) {
        fail TypeMismatch(col, tds_type: 0, want: "?Uuid")
    }
    if self.IsNull(col) {
        return none
    }
    return some(try self.Uuid(col))
}

/// Reads column col as formatted lowercase RFC 4122 UUID string in a.
export Row.UuidStr(&self, a: &Arena, col: int): Error!str from a {
    u := try self.Uuid(col)
    return try FormatUuid(a, u)
}

/// Reads nullable column col as formatted UUID string in a.
export Row.UuidStrOpt(&self, a: &Arena, col: int): Error!?str from a {
    if !RowInBounds(self, col) {
        fail TypeMismatch(col, tds_type: 0, want: "?Uuid")
    }
    if self.IsNull(col) {
        return none
    }
    u := try self.Uuid(col)
    return some(try FormatUuid(a, u))
}

/// Reads column col as SqlDate.
export Row.Date(&self, col: int): Error!SqlDate {
    if !RowInBounds(self, col) {
        fail TypeMismatch(col, tds_type: 0, want: "SqlDate")
    }
    return match self.values[col] {
        .Date(v) { v }
        _ { fail TypeMismatch(col, tds_type: RowColType(self, col), want: "SqlDate") }
    }
}

/// Reads nullable column col as ?SqlDate.
export Row.DateOpt(&self, col: int): Error!?SqlDate {
    if !RowInBounds(self, col) {
        fail TypeMismatch(col, tds_type: 0, want: "?SqlDate")
    }
    if self.IsNull(col) {
        return none
    }
    return some(try self.Date(col))
}

/// Reads column col as SqlTime.
export Row.Time(&self, col: int): Error!SqlTime {
    if !RowInBounds(self, col) {
        fail TypeMismatch(col, tds_type: 0, want: "SqlTime")
    }
    return match self.values[col] {
        .Time(v) { v }
        _ { fail TypeMismatch(col, tds_type: RowColType(self, col), want: "SqlTime") }
    }
}

/// Reads nullable column col as ?SqlTime.
export Row.TimeOpt(&self, col: int): Error!?SqlTime {
    if !RowInBounds(self, col) {
        fail TypeMismatch(col, tds_type: 0, want: "?SqlTime")
    }
    if self.IsNull(col) {
        return none
    }
    return some(try self.Time(col))
}

/// Reads column col as SqlDateTime2 (also DATETIME/SMALLDATETIME).
export Row.DateTime2(&self, col: int): Error!SqlDateTime2 {
    if !RowInBounds(self, col) {
        fail TypeMismatch(col, tds_type: 0, want: "SqlDateTime2")
    }
    return match self.values[col] {
        .DateTime2(v) { v }
        _ { fail TypeMismatch(col, tds_type: RowColType(self, col), want: "SqlDateTime2") }
    }
}

/// Reads nullable column col as ?SqlDateTime2.
export Row.DateTime2Opt(&self, col: int): Error!?SqlDateTime2 {
    if !RowInBounds(self, col) {
        fail TypeMismatch(col, tds_type: 0, want: "?SqlDateTime2")
    }
    if self.IsNull(col) {
        return none
    }
    return some(try self.DateTime2(col))
}

/// Reads column col as SqlDateTimeOffset.
export Row.DateTimeOffset(&self, col: int): Error!SqlDateTimeOffset {
    if !RowInBounds(self, col) {
        fail TypeMismatch(col, tds_type: 0, want: "SqlDateTimeOffset")
    }
    return match self.values[col] {
        .DateTimeOffset(v) { v }
        _ { fail TypeMismatch(col, tds_type: RowColType(self, col), want: "SqlDateTimeOffset") }
    }
}

/// Reads nullable column col as ?SqlDateTimeOffset.
export Row.DateTimeOffsetOpt(&self, col: int): Error!?SqlDateTimeOffset {
    if !RowInBounds(self, col) {
        fail TypeMismatch(col, tds_type: 0, want: "?SqlDateTimeOffset")
    }
    if self.IsNull(col) {
        return none
    }
    return some(try self.DateTimeOffset(col))
}

// --- Mixed-endian SQL Server GUID <-> RFC 4122 UUID conversion ---

/// Swaps between RFC 4122 big-endian UUID bytes and SQL Server mixed-endian
/// UNIQUEIDENTIFIER wire bytes (Data1 4B LE, Data2 2B LE, Data3 2B LE, Data4 8B BE).
/// This transform is its own inverse.
export SwapUuidEndian(b: [16]u8): [16]u8 {
    return [
        b[3],
        b[2],
        b[1],
        b[0],
        b[5],
        b[4],
        b[7],
        b[6],
        b[8],
        b[9],
        b[10],
        b[11],
        b[12],
        b[13],
        b[14],
        b[15],
    ]
}

const HexLower: [16]u8 = [
    b'0',
    b'1',
    b'2',
    b'3',
    b'4',
    b'5',
    b'6',
    b'7',
    b'8',
    b'9',
    b'a',
    b'b',
    b'c',
    b'd',
    b'e',
    b'f',
]

/// Formats a 16-byte RFC 4122 UUID as lowercase `xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx` in a.
export FormatUuid(a: &Arena, u: [16]u8): OutOfMemory!str from a {
    var out := try a.Slice[u8](36)
    var o := 0
    for i in 0..16 {
        if i == 4 || i == 6 || i == 8 || i == 10 {
            out[o] = b'-'
            o += 1
        }
        out[o] = HexLower[int(u[i] >> 4)]
        out[o + 1] = HexLower[int(u[i] & 0x0F)]
        o += 2
    }
    return str.From(out[..]) else return ""
}

/// Parses a standard hyphenated RFC 4122 UUID string (`xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx`)
/// into 16 big-endian bytes.
export ParseUuid(s: str): Error![16]u8 {
    b := s.AsBytes()
    if b.Len() != 36 || b[8] != b'-' || b[13] != b'-' || b[18] != b'-' || b[23] != b'-' {
        fail Protocol(detail: "invalid UUID string format")
    }
    var out: [16]u8 = [0; 16]
    var i := 0
    var o := 0
    for o < 16 {
        if i == 8 || i == 13 || i == 18 || i == 23 {
            i += 1
        }
        hi := HexVal(b[i])
        lo := HexVal(b[i + 1])
        if hi < 0 || lo < 0 {
            fail Protocol(detail: "invalid hex digit in UUID")
        }
        out[o] = Trunc[u8]((hi << 4) | lo)
        i += 2
        o += 1
    }
    return out
}

// --- Lossless 128-bit DECIMAL / NUMERIC / MONEY base-10 codec ---

struct ParsedDecimal {
    neg: bool
    precision: u8
    scale: u8
    words: [4]u32
}

// Parses a base-10 decimal string (up to 38 significant digits) into sign,
// precision, scale, and 128-bit little-endian magnitude words.
ParseDecimalStr(s: str): Error!ParsedDecimal {
    t := s.Trim()
    b := t.AsBytes()
    if b.Len() == 0 {
        fail Protocol(detail: "empty decimal string")
    }
    var i := 0
    var neg := false
    if b[0] == b'-' {
        neg = true
        i = 1
    } else if b[0] == b'+' {
        i = 1
    }
    if i >= b.Len() {
        fail Protocol(detail: "decimal string has no digits")
    }
    var words: [4]u32 = [0, 0, 0, 0]
    var seen_dot := false
    var digits := 0
    var sig_digits := 0
    var scale := 0
    var non_zero := false
    for i < b.Len() {
        c := b[i]
        i += 1
        if c == b'.' {
            if seen_dot {
                fail Protocol(detail: "multiple decimal points")
            }
            seen_dot = true
            continue
        }
        if c < b'0' || c > b'9' {
            fail Protocol(detail: "invalid character in decimal string")
        }
        d := u64(c - b'0')
        digits += 1
        if seen_dot {
            scale += 1
        }
        if d != 0 || non_zero {
            non_zero = true
            sig_digits += 1
        }
        // Multiply 128-bit words by 10 and add d.
        var carry := d
        for k in 0..4 {
            v := u64(words[k]) * 10 + carry
            words[k] = Trunc[u32](v & 0xFFFF_FFFF)
            carry = v >> 32
        }
        if carry != 0 {
            fail Protocol(detail: "decimal value overflows 128-bit TDS DECIMAL")
        }
    }
    if digits == 0 {
        fail Protocol(detail: "decimal string has no digits")
    }
    var prec := if sig_digits > scale { sig_digits } else { scale }
    if prec == 0 {
        prec = 1
    }
    if prec > 38 || scale > 38 {
        fail Protocol(detail: "decimal precision or scale exceeds 38")
    }
    if !non_zero {
        neg = false
    }
    return ParsedDecimal(neg, precision: Trunc[u8](prec), scale: Trunc[u8](scale), words)
}

// Formats a TDS DECIMALN sign (1=non-neg, 0=neg), scale, and 128-bit LE words
// into an exact lossless base-10 string in a.
FormatDecimal128(a: &Arena, sign_byte: u8, scale: u8, words_in: [4]u32): OutOfMemory!str from a {
    var w := words_in
    var rev: [44]u8 = [0; 44]
    var ndig := 0
    for {
        if w[0] == 0 && w[1] == 0 && w[2] == 0 && w[3] == 0 {
            break
        }
        var rem: u64 = 0
        var k := 3
        for k >= 0 {
            cur := (rem << 32) | u64(w[k])
            w[k] = Trunc[u32](cur / 10)
            rem = cur % 10
            k -= 1
        }
        rev[ndig] = Trunc[u8](b'0' + Trunc[u8](rem))
        ndig += 1
    }
    is_zero := ndig == 0
    if is_zero {
        rev[0] = b'0'
        ndig = 1
    }
    sc := int(scale)
    neg := sign_byte == 0 && !is_zero

    var t := Text.New(a)
    if neg {
        try t.Push("-")
    }
    if sc == 0 {
        var j := ndig - 1
        for j >= 0 {
            try t.PushChar(char(rev[j]))
            j -= 1
        }
    } else if ndig <= sc {
        try t.Push("0.")
        for _ in 0..(sc - ndig) {
            try t.Push("0")
        }
        var j := ndig - 1
        for j >= 0 {
            try t.PushChar(char(rev[j]))
            j -= 1
        }
    } else {
        int_digits := ndig - sc
        var j := ndig - 1
        for _ in 0..int_digits {
            try t.PushChar(char(rev[j]))
            j -= 1
        }
        try t.Push(".")
        for j >= 0 {
            try t.PushChar(char(rev[j]))
            j -= 1
        }
    }
    return try a.Dup(t.Str())
}

// Formats a MONEY / SMALLMONEY scaled integer (units of 10^-4) as exact base-10 string.
FormatMoneyScaled(a: &Arena, raw: i64): OutOfMemory!str from a {
    var neg := raw < 0
    var mag: u64 = if neg { 0 -% Trunc[u64](raw) } else { Trunc[u64](raw) }
    words: [4]u32 = [
        Trunc[u32](mag & 0xFFFF_FFFF),
        Trunc[u32](mag >> 32),
        0,
        0,
    ]
    return try FormatDecimal128(a, if neg { 0 } else { 1 }, 4, words)
}

// --- Proleptic Gregorian Calendar Helpers (Howard Hinnant) ---

// Days since 1970-01-01 for civil date (y, m, d).
DaysFromCivil(y: i64, m: int, d: int): i64 {
    yy := if m <= 2 { y - 1 } else { y }
    era := if yy >= 0 { yy / 400 } else { (yy - 399) / 400 }
    yoe := yy - era * 400
    mp := if m > 2 { m - 3 } else { m + 9 }
    doy := i64((153 * mp + 2) / 5 + d - 1)
    doe := yoe * 365 + yoe / 4 - yoe / 100 + doy
    return era * 146_097 + doe - 719_468
}

// Civil date (y, m, d) from days since 1970-01-01.
CivilFromDays(days: i64): SqlDate {
    z := days + 719_468
    era := if z >= 0 { z / 146_097 } else { (z - 146_096) / 146_097 }
    doe := z - era * 146_097
    yoe := (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365
    doy := doe - (365 * yoe + yoe / 4 - yoe / 100)
    mp := (5 * doy + 2) / 153
    d := int(doy - (153 * mp + 2) / 5 + 1)
    m := int(if mp < 10 { mp + 3 } else { mp - 9 })
    y := yoe + era * 400
    year := if m <= 2 { y + 1 } else { y }
    return SqlDate(year: Trunc[i32](year), month: Trunc[u8](m), day: Trunc[u8](d))
}

// Converts SqlDate to TDS 3-byte unsigned day count since 0001-01-01,
// rejecting dates outside 0001-01-01..9999-12-31 or invalid calendar dates.
SqlDateToTdsDays(d: SqlDate): Error!u32 {
    if d.year < 1 || d.year > 9999 || d.month < 1 || d.month > 12 || d.day < 1 || d.day > 31 {
        fail Protocol(detail: "SqlDate out of valid range 0001-01-01..9999-12-31")
    }
    days := DaysFromCivil(i64(d.year), int(d.month), int(d.day)) + Days0001To1970
    if days < 0 || days > 3_652_058 {
        fail Protocol(detail: "SqlDate out of valid range 0001-01-01..9999-12-31")
    }
    back := TdsDaysToSqlDate(Trunc[u32](days))
    if back.year != d.year || back.month != d.month || back.day != d.day {
        fail Protocol(detail: "invalid calendar SqlDate")
    }
    return Trunc[u32](days)
}

// Converts TDS 3-byte unsigned day count since 0001-01-01 to SqlDate.
TdsDaysToSqlDate(tds_days: u32): SqlDate {
    return CivilFromDays(i64(tds_days) - Days0001To1970)
}

// Scale factor (nanoseconds per tick) for TDS TIME/DATETIME2/DATETIMEOFFSET scale 0..7.
TdsTimeUnitNanos(scale: u8): u64 {
    return match scale {
        0 { 1_000_000_000 }
        1 { 100_000_000 }
        2 { 10_000_000 }
        3 { 1_000_000 }
        4 { 100_000 }
        5 { 10_000 }
        6 { 1_000 }
        _ { 100 }
    }
}

// Wire byte width of TDS time component for scale 0..7.
TdsTimeByteLen(scale: u8): int {
    if scale <= 2 {
        return 3
    }
    if scale <= 4 {
        return 4
    }
    return 5
}

// Decodes 3..5 little-endian bytes of ticks at `scale` into SqlTime.
DecodeTdsTime(raw: []u8, scale: u8): SqlTime {
    var ticks: u64 = 0
    for i in 0..raw.Len() {
        ticks |= u64(raw[i]) << Trunc[u64](i * 8)
    }
    total_ns := ticks * TdsTimeUnitNanos(scale)
    total_sec := total_ns / 1_000_000_000
    nanos := Trunc[u32](total_ns % 1_000_000_000)
    hour := Trunc[u8]((total_sec / 3600) % 24)
    minute := Trunc[u8]((total_sec / 60) % 60)
    second := Trunc[u8](total_sec % 60)
    return SqlTime(hour, minute, second, nanos, scale)
}

// Encodes (hour, minute, second, nanos) at `scale` into 3..5 little-endian bytes.
EncodeTdsTime(
    buf: mut List[u8],
    hour: u8,
    minute: u8,
    second: u8,
    nanos: u32,
    scale: u8,
): OutOfMemory!void {
    total_ns := (u64(hour) * 3600 + u64(minute) * 60 + u64(second)) * 1_000_000_000 + u64(nanos)
    ticks := total_ns / TdsTimeUnitNanos(scale)
    nbytes := TdsTimeByteLen(scale)
    for i in 0..nbytes {
        try buf.Push(Trunc[u8]((ticks >> Trunc[u64](i * 8)) & 0xFF))
    }
}

// Encodes 3-byte LE TDS date (days since 0001-01-01).
EncodeTdsDate(buf: mut List[u8], d: SqlDate): Error!void {
    days := try SqlDateToTdsDays(d)
    try buf.Push(Trunc[u8](days & 0xFF))
    try buf.Push(Trunc[u8]((days >> 8) & 0xFF))
    try buf.Push(Trunc[u8]((days >> 16) & 0xFF))
}

// Shifts a civil UTC date+time by delta_minutes (positive for UTC->local, negative for local->UTC).
ShiftCivilMinutes(
    year: i32,
    month: u8,
    day: u8,
    hour: u8,
    minute: u8,
    second: u8,
    delta_minutes: i32,
): (date: SqlDate, hour: u8, minute: u8, second: u8) {
    base_days := DaysFromCivil(i64(year), int(month), int(day))
    total_sec := i64(hour) * 3600 + i64(minute) * 60 + i64(second) + i64(delta_minutes) * 60
    var day_carry: i64 = 0
    var sec_in_day := total_sec
    if sec_in_day >= 86_400 {
        day_carry = sec_in_day / 86_400
        sec_in_day = sec_in_day % 86_400
    } else if sec_in_day < 0 {
        day_carry = (sec_in_day - 86_399) / 86_400
        sec_in_day = sec_in_day - day_carry * 86_400
    }
    d := CivilFromDays(base_days + day_carry)
    return (
        date: d,
        hour: Trunc[u8](sec_in_day / 3600),
        minute: Trunc[u8]((sec_in_day / 60) % 60),
        second: Trunc[u8](sec_in_day % 60),
    )
}

// Windows-1252 high-byte (0x80..0x9F) mapping to Unicode code points for legacy VARCHAR decoding.
const Cp1252Table: [32]u32 = [
    0x20AC,
    0x0081,
    0x201A,
    0x0192,
    0x201E,
    0x2026,
    0x2020,
    0x2021,
    0x02C6,
    0x2030,
    0x0160,
    0x2039,
    0x0152,
    0x008D,
    0x017D,
    0x008F,
    0x0090,
    0x2018,
    0x2019,
    0x201C,
    0x201D,
    0x2022,
    0x2013,
    0x2014,
    0x02DC,
    0x2122,
    0x0161,
    0x203A,
    0x0153,
    0x009D,
    0x017E,
    0x0178,
]

// Decodes VARCHAR/CHAR bytes into UTF-8: returns a direct copy when valid UTF-8,
// otherwise decodes as Windows-1252 so legacy collations never fail Utf8Error.
DecodeVarcharBytes(a: &Arena, raw: []u8): OutOfMemory!str from a {
    if raw.Len() == 0 {
        return ""
    }
    valid := str.From(raw) else {
        var t := Text.New(a)
        for b in raw {
            if b < 0x80 {
                try t.PushChar(Cast[char](u32(b)))
            } else if b >= 0xA0 {
                try t.PushChar(Cast[char](u32(b)))
            } else {
                try t.PushChar(Cast[char](Cp1252Table[int(b - 0x80)]))
            }
        }
        return try a.Dup(t.Str())
    }
    return try a.Dup(valid)
}
