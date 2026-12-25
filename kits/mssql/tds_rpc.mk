// Why: parameterized SQL execution (sp_executesql), stored procedure calls
// with OUTPUT parameters, SQL batches, and native TDS transaction manager
// commands must share exact TDS 7.4 ALL_HEADERS and typed RPC parameter encoding
// so SQL injection is structurally impossible.
//
// What: AppendAllHeaders, EncodeSqlBatch, EncodeSpExecuteSql, EncodeCallProc,
// EncodeTransMgrBegin, EncodeTransMgrCommit, EncodeTransMgrRollback,
// EncodeTransMgrSavepoint, and ParamSqlDecl / AppendRpcParam encoders.
//
// How: pure safe Mk building exact MS-TDS 2.2.6.1 / 2.2.6.6 / 2.2.6.8 payloads
// into an arena List[u8], automatically switching NVARCHAR/VARBINARY to PLP
// when payloads exceed 8,000 bytes.

import std.text

// Well-known SQL Server RPC ProcID for sp_executesql (MS-TDS 2.2.6.6).
const ProcIdExecuteSql: u16 = 10

// Transaction Manager Request types (MS-TDS 2.2.6.8).
const TmBeginXact: u16 = 5
const TmCommitXact: u16 = 7
const TmRollbackXact: u16 = 8
const TmSaveXact: u16 = 9

// Appends TDS 7.2+ ALL_HEADERS with TransactionDescriptor header (22 bytes).
AppendAllHeaders(buf: mut List[u8], tx_desc: u64): OutOfMemory!void {
    try {
        PushU32LE(buf, 22)      // TotalLength
        PushU32LE(buf, 18)      // HeaderLength
        PushU16LE(buf, 0x0002)  // HeaderType = TransactionDescriptor
        PushU64LE(buf, tx_desc) // TransactionDescriptor
        PushU32LE(buf, 1)       // OutstandingRequestCount
    }
}

// Encodes a SQL_BATCH (0x01) payload: ALL_HEADERS + UTF-16LE SQL text.
EncodeSqlBatch(a: &Arena, tx_desc: u64, sql: str, limits: Limits): Error![]u8 from a {
    lim := EffectiveLimits(limits)
    if sql.Len() > lim.max_message_bytes {
        fail Protocol(detail: "SQL batch exceeds max_message_bytes")
    }
    var buf := List[u8].New(a)
    try AppendAllHeaders(mut buf, tx_desc)
    _ = try PushUtf16LE(a, mut buf, sql)
    if buf.Len() > lim.max_message_bytes {
        fail Protocol(detail: "SQL batch exceeds max_message_bytes")
    }
    return buf.Done()[..]
}

// Returns the SQL type declaration for `@pN` inside sp_executesql `@params`.
ParamSqlDecl(a: &Arena, p: &Param): Error!str from a {
    return match *p {
        .Null { "NVARCHAR(1)" }
        .NullBytes { "VARBINARY(MAX)" }
        .Bool(..) { "BIT" }
        .I16(..) { "SMALLINT" }
        .I32(..) { "INT" }
        .I64(..) | .Int(..) { "BIGINT" }
        .F32(..) { "REAL" }
        .F64(..) { "FLOAT" }
        .Str(v) {
            var sc := try a.Sub()
            defer sc.Free()
            units := try text.ToUtf16(&sc, v)
            if units.Len() * 2 > 8000 { "NVARCHAR(MAX)" } else { "NVARCHAR(4000)" }
        }
        .Bytes(v) { if v.Len() > 8000 { "VARBINARY(MAX)" } else { "VARBINARY(8000)" } }
        .Uuid(..) { "UNIQUEIDENTIFIER" }
        .Decimal(v) {
            d := try ParseDecimalStr(v)
            try a.Fmt("DECIMAL({d.precision},{d.scale})")
        }
        .Date(..) { "DATE" }
        .DateTime2(v) {
            sc := if v.scale > 7 { u8(7) } else { v.scale }
            try a.Fmt("DATETIME2({sc})")
        }
        .DateTimeOffset(v) {
            sc := if v.scale > 7 { u8(7) } else { v.scale }
            try a.Fmt("DATETIMEOFFSET({sc})")
        }
    }
}

AppendParamHeader(a: &Arena, buf: mut List[u8], name: str, status_flags: u8): Error!void {
    if name.Len() == 0 {
        try PushU8(buf, 0)
        try PushU8(buf, status_flags)
        return
    }
    var sc := try a.Sub()
    defer sc.Free()
    units := try text.ToUtf16(&sc, name)
    if units.Len() > 255 {
        fail Protocol(detail: "RPC parameter name exceeds 255 UTF-16 code units")
    }
    try PushU8(buf, Trunc[u8](units.Len()))
    for u in units {
        try PushU16LE(buf, u)
    }
    try PushU8(buf, status_flags)
}

// Appends an NVARCHAR (regular <= 8000B or PLP > 8000B) RPC parameter payload.
AppendRpcNVarChar(
    a: &Arena,
    buf: mut List[u8],
    name: str,
    status_flags: u8,
    value: str,
    force_plp: bool,
    max_msg: int,
): Error!void {
    if value.Len() > max_msg {
        fail Protocol(detail: "RPC NVARCHAR parameter exceeds max_message_bytes")
    }
    try AppendParamHeader(a, buf, name, status_flags)
    var sc := try a.Sub()
    defer sc.Free()
    units := try text.ToUtf16(&sc, value)
    blen := units.Len() * 2
    if blen > max_msg || blen > 0x7FFF_FFFF {
        fail Protocol(detail: "RPC NVARCHAR parameter exceeds max_message_bytes")
    }
    use_plp := force_plp || blen > 8000

    try PushU8(buf, TdsNVarChar)
    if use_plp {
        try {
            PushU16LE(buf, 0xFFFF)
            PushBytes(buf, &DefaultCollation)
            PushU64LE(buf, Cast[u64](blen))
        }
        if blen > 0 {
            try PushU32LE(buf, Trunc[u32](blen))
            for u in units {
                try PushU16LE(buf, u)
            }
        }
        try PushU32LE(buf, 0) // PLP terminator
    } else {
        try {
            PushU16LE(buf, 8000)
            PushBytes(buf, &DefaultCollation)
            PushU16LE(buf, Trunc[u16](blen))
        }
        for u in units {
            try PushU16LE(buf, u)
        }
    }
}

// Appends one typed RPC parameter (name + status + TYPE_INFO + wire value).
AppendRpcParam(
    a: &Arena,
    buf: mut List[u8],
    name: str,
    status_flags: u8,
    p: &Param,
    max_msg: int,
): Error!void {
    match *p {
        .Null {
            try {
                AppendParamHeader(a, buf, name, status_flags)
                PushU8(buf, TdsNVarChar)
                PushU16LE(buf, 2)
                PushBytes(buf, &DefaultCollation)
                PushU16LE(buf, 0xFFFF) // NULL
            }
        }
        .NullBytes {
            try {
                AppendParamHeader(a, buf, name, status_flags)
                PushU8(buf, TdsBigVarBin)
                PushU16LE(buf, 0xFFFF)                // PLP
                PushU64LE(buf, 0xFFFF_FFFF_FFFF_FFFF) // PLP_NULL
            }
        }
        .Bool(v) {
            try {
                AppendParamHeader(a, buf, name, status_flags)
                PushU8(buf, TdsBitN)
                PushU8(buf, 1)
                PushU8(buf, 1)
                PushU8(buf, if v { 1 } else { 0 })
            }
        }
        .I16(v) {
            try {
                AppendParamHeader(a, buf, name, status_flags)
                PushU8(buf, TdsIntN)
                PushU8(buf, 2)
                PushU8(buf, 2)
                PushU16LE(buf, Trunc[u16](v))
            }
        }
        .I32(v) {
            try {
                AppendParamHeader(a, buf, name, status_flags)
                PushU8(buf, TdsIntN)
                PushU8(buf, 4)
                PushU8(buf, 4)
                PushU32LE(buf, Trunc[u32](v))
            }
        }
        .I64(v) {
            try {
                AppendParamHeader(a, buf, name, status_flags)
                PushU8(buf, TdsIntN)
                PushU8(buf, 8)
                PushU8(buf, 8)
                PushU64LE(buf, Trunc[u64](v))
            }
        }
        .Int(v) {
            try {
                AppendParamHeader(a, buf, name, status_flags)
                PushU8(buf, TdsIntN)
                PushU8(buf, 8)
                PushU8(buf, 8)
                PushU64LE(buf, Trunc[u64](i64(v)))
            }
        }
        .F32(v) {
            try {
                AppendParamHeader(a, buf, name, status_flags)
                PushU8(buf, TdsFltN)
                PushU8(buf, 4)
                PushU8(buf, 4)
                PushU32LE(buf, v.Bits())
            }
        }
        .F64(v) {
            try {
                AppendParamHeader(a, buf, name, status_flags)
                PushU8(buf, TdsFltN)
                PushU8(buf, 8)
                PushU8(buf, 8)
                PushU64LE(buf, v.Bits())
            }
        }
        .Str(v) {
            try AppendRpcNVarChar(a, buf, name, status_flags, v, false, max_msg)
        }
        .Bytes(v) {
            if v.Len() > max_msg || v.Len() > 0x7FFF_FFFF {
                fail Protocol(detail: "RPC VARBINARY parameter exceeds max_message_bytes")
            }
            try AppendParamHeader(a, buf, name, status_flags)
            try PushU8(buf, TdsBigVarBin)
            if v.Len() > 8000 {
                try {
                    PushU16LE(buf, 0xFFFF) // PLP
                    PushU64LE(buf, Cast[u64](v.Len()))
                    PushU32LE(buf, Trunc[u32](v.Len()))
                    PushBytes(buf, v)
                    PushU32LE(buf, 0) // PLP terminator
                }
            } else {
                try {
                    PushU16LE(buf, 8000)
                    PushU16LE(buf, Trunc[u16](v.Len()))
                    PushBytes(buf, v)
                }
            }
        }
        .Uuid(v) {
            try {
                AppendParamHeader(a, buf, name, status_flags)
                PushU8(buf, TdsGuid)
                PushU8(buf, 16)
                PushU8(buf, 16)
            }
            wire := SwapUuidEndian(v)
            try PushBytes(buf, &wire)
        }
        .Decimal(v) {
            d := try ParseDecimalStr(v)
            try {
                AppendParamHeader(a, buf, name, status_flags)
                PushU8(buf, TdsDecimalN)
                PushU8(buf, 17) // MaxLen
                PushU8(buf, d.precision)
                PushU8(buf, d.scale)
                PushU8(buf, 17)                        // Value len
                PushU8(buf, if d.neg { 0 } else { 1 }) // 1 = non-negative, 0 = negative!
            }
            for k in 0..4 {
                try PushU32LE(buf, d.words[k])
            }
        }
        .Date(v) {
            days := try SqlDateToTdsDays(v)
            try {
                AppendParamHeader(a, buf, name, status_flags)
                PushU8(buf, TdsDate)
                PushU8(buf, 3)
                EncodeTdsDate(buf, days)
            }
        }
        .DateTime2(v) {
            if v.hour > 23 || v.minute > 59 || v.second > 59 || v.nanos >= 1_000_000_000 {
                fail Protocol(detail: "invalid DATETIME2 clock")
            }
            days := try SqlDateToTdsDays(SqlDate(year: v.year, month: v.month, day: v.day))
            sc := if v.scale > 7 { u8(7) } else { v.scale }
            try {
                AppendParamHeader(a, buf, name, status_flags)
                PushU8(buf, TdsDateTime2)
                PushU8(buf, sc)
            }
            tlen := TdsTimeByteLen(sc)
            try {
                PushU8(buf, Trunc[u8](tlen + 3))
                EncodeTdsTime(buf, v.hour, v.minute, v.second, v.nanos, sc)
                EncodeTdsDate(buf, days)
            }
        }
        .DateTimeOffset(v) {
            // Validate the local time and its UTC date before writing the header.
            if v.nanos >= 1_000_000_000 { fail Protocol(detail: "invalid DATETIMEOFFSET fraction") }
            utc := try ShiftCivilMinutes(
                v.year,
                v.month,
                v.day,
                v.hour,
                v.minute,
                v.second,
                -i32(v.offset_minutes),
            )
            days := try SqlDateToTdsDays(utc.date)
            sc := if v.scale > 7 { u8(7) } else { v.scale }
            try {
                AppendParamHeader(a, buf, name, status_flags)
                PushU8(buf, TdsDateTimeOffset)
                PushU8(buf, sc)
            }
            tlen := TdsTimeByteLen(sc)
            try {
                PushU8(buf, Trunc[u8](tlen + 5))
                EncodeTdsTime(buf, utc.hour, utc.minute, utc.second, v.nanos, sc)
                EncodeTdsDate(buf, days)
                PushU16LE(buf, Trunc[u16](v.offset_minutes))
            }
        }
    }
}

// Encodes an RPC_REQUEST (0x03) invoking sp_executesql (ProcID = 10) with
// auto-generated `@p1 .. @pN` parameter declarations and typed wire values.
EncodeSpExecuteSql(
    a: &Arena,
    tx_desc: u64,
    sql: str,
    params: []Param,
    limits: Limits,
): Error![]u8 from a {
    max_msg := EffectiveLimits(limits).max_message_bytes
    var buf := List[u8].New(a)
    try {
        AppendAllHeaders(mut buf, tx_desc)
        // ProcID = 10 (sp_executesql): NameLenProcID = 0xFFFF, ProcID = 10, OptionFlags = 0.
        PushU16LE(mut buf, 0xFFFF)
        PushU16LE(mut buf, ProcIdExecuteSql)
        PushU16LE(mut buf, 0)

        // Param 1 (unnamed): @statement
        AppendRpcNVarChar(a, mut buf, "", 0, sql, false, max_msg)
    }

    // Param 2 (unnamed): @params declaration list "@p1 INT, @p2 NVARCHAR(4000), ..."
    var decl := Text.New(a)
    for i in 0..params.Len() {
        if i > 0 {
            try decl.Push(", ")
        }
        pdecl := try ParamSqlDecl(a, &params[i])
        pnum := i + 1
        pname := try a.Fmt("@p{pnum} {pdecl}")
        try decl.Push(pname)
    }
    try AppendRpcNVarChar(a, mut buf, "", 0, decl.Str(), false, max_msg)

    // Params 3..N+2: named "@p1" .. "@pN"
    for i in 0..params.Len() {
        pnum := i + 1
        pname := try a.Fmt("@p{pnum}")
        try AppendRpcParam(a, mut buf, pname, 0, &params[i], max_msg)
        if buf.Len() > max_msg {
            fail Protocol(detail: "RPC sp_executesql message exceeds max_message_bytes")
        }
    }

    if buf.Len() > max_msg {
        fail Protocol(detail: "RPC sp_executesql message exceeds max_message_bytes")
    }
    return buf.Done()[..]
}

// Encodes an RPC_REQUEST (0x03) calling named stored procedure `proc_name`
// with NamedParams (supporting INPUT and OUTPUT / fByRefValue parameters).
EncodeCallProc(
    a: &Arena,
    tx_desc: u64,
    proc_name: str,
    params: []NamedParam,
    limits: Limits,
): Error![]u8 from a {
    max_msg := EffectiveLimits(limits).max_message_bytes
    var sc := try a.Sub()
    defer sc.Free()
    punits := try text.ToUtf16(&sc, proc_name)
    if punits.Len() == 0 || punits.Len() >= 0xFFFF {
        fail Protocol(detail: "invalid stored procedure name length")
    }

    var buf := List[u8].New(a)
    try AppendAllHeaders(mut buf, tx_desc)
    try PushU16LE(mut buf, Trunc[u16](punits.Len()))
    for u in punits {
        try PushU16LE(mut buf, u)
    }
    try PushU16LE(mut buf, 0) // OptionFlags

    for np in params {
        var pname := np.name
        if pname.Len() > 0 && pname.Byte(0) != b'@' {
            pname = try a.Fmt("@{np.name}")
        }
        flags: u8 = if np.output { 0x01 } else { 0x00 }
        try AppendRpcParam(a, mut buf, pname, flags, &np.value, max_msg)
        if buf.Len() > max_msg {
            fail Protocol(detail: "RPC CallProc message exceeds max_message_bytes")
        }
    }
    if buf.Len() > max_msg {
        fail Protocol(detail: "RPC CallProc message exceeds max_message_bytes")
    }
    return buf.Done()[..]
}

// Encodes TRANS_MGR_REQ (0x0E) TM_BEGIN_XACT.
EncodeTransMgrBegin(a: &Arena, tx_desc: u64, iso: Isolation): OutOfMemory![]u8 from a {
    var buf := List[u8].New(a)
    try {
        AppendAllHeaders(mut buf, tx_desc)
        PushU16LE(mut buf, TmBeginXact)
        PushU8(mut buf, IsolationByte(iso))
        PushU8(mut buf, 0) // unnamed transaction (B_VARCHAR len = 0)
    }
    return buf.Done()[..]
}

// Encodes TRANS_MGR_REQ (0x0E) TM_COMMIT_XACT.
EncodeTransMgrCommit(a: &Arena, tx_desc: u64): OutOfMemory![]u8 from a {
    var buf := List[u8].New(a)
    try {
        AppendAllHeaders(mut buf, tx_desc)
        PushU16LE(mut buf, TmCommitXact)
        PushU8(mut buf, 0) // Name len = 0
        PushU8(mut buf, 0) // Flags = 0 (non-chained)
    }
    return buf.Done()[..]
}

// Encodes TRANS_MGR_REQ (0x0E) TM_ROLLBACK_XACT (empty name rolls back whole tx;
// non-empty savepoint name rolls back to that savepoint).
// Per MS-TDS 2.2.6.8, the transaction/savepoint name length prefix is in BYTES.
EncodeTransMgrRollback(a: &Arena, tx_desc: u64, savepoint: str): Error![]u8 from a {
    var buf := List[u8].New(a)
    try AppendAllHeaders(mut buf, tx_desc)
    try PushU16LE(mut buf, TmRollbackXact)
    if savepoint.Len() == 0 {
        try PushU8(mut buf, 0)
    } else {
        var sc := try a.Sub()
        defer sc.Free()
        units := try text.ToUtf16(&sc, savepoint)
        blen := units.Len() * 2
        if blen > 255 { fail Protocol(detail: "savepoint name exceeds 255 UTF-16LE bytes") }
        try PushU8(mut buf, Trunc[u8](blen))
        for u in units {
            try PushU16LE(mut buf, u)
        }
    }
    try PushU8(mut buf, 0) // Flags = 0
    return buf.Done()[..]
}

// Encodes TRANS_MGR_REQ (0x0E) TM_SAVE_XACT for a named savepoint.
// Per MS-TDS 2.2.6.8, the savepoint name length prefix is in BYTES.
EncodeTransMgrSavepoint(a: &Arena, tx_desc: u64, name: str): Error![]u8 from a {
    var sc := try a.Sub()
    defer sc.Free()
    units := try text.ToUtf16(&sc, name)
    blen := units.Len() * 2
    if blen == 0 || blen > 255 {
        fail Protocol(detail: "savepoint name must be 1..255 UTF-16LE bytes")
    }
    var buf := List[u8].New(a)
    try {
        AppendAllHeaders(mut buf, tx_desc)
        PushU16LE(mut buf, TmSaveXact)
        PushU8(mut buf, Trunc[u8](blen))
    }
    for u in units {
        try PushU16LE(mut buf, u)
    }
    return buf.Done()[..]
}
