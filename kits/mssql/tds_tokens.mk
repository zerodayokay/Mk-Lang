// Why: every SQL Server response (login, queries, stored procedures, DML,
// transactions, errors) arrives as a TDS 7.4 token stream inside 0x04 messages,
// requiring exact binary decoding of COLMETADATA, ROW, NBCROW, PLP, DONE*,
// ENVCHANGE, LOGINACK, ERROR, INFO, RETURNSTATUS, RETURNVALUE, and SSPI.
//
// What: TokReader cursor, SessionState, LoginAckInfo, DecodedResponse,
// DecodeTokenStream, DecodeColValue, and DecodePlp.
//
// How: pure safe zero-unsafe cursor over the reassembled message byte slice,
// strictly bounds-checked against Limits and allocating decoded values into the
// caller's arena.

// TDS 7.4 token identifiers (MS-TDS 2.2.4).
const TokReturnStatus: u8 = 0x79
const TokColMetadata: u8 = 0x81
const TokTabName: u8 = 0xA4
const TokColInfo: u8 = 0xA5
const TokOrder: u8 = 0xA9
const TokError: u8 = 0xAA
const TokInfo: u8 = 0xAB
const TokReturnValue: u8 = 0xAC
const TokLoginAck: u8 = 0xAD
const TokFeatureExtAck: u8 = 0xAE
const TokRow: u8 = 0xD1
const TokNbcRow: u8 = 0xD2
const TokEnvChange: u8 = 0xE3
const TokSessionState: u8 = 0xE4
const TokSspi: u8 = 0xED
const TokFedAuthInfo: u8 = 0xEE
const TokDone: u8 = 0xFD
const TokDoneProc: u8 = 0xFE
const TokDoneInProc: u8 = 0xFF

// DONE / DONEPROC / DONEINPROC status bits (MS-TDS 2.2.7.5).
const DoneMore: u16 = 0x0001
const DoneError: u16 = 0x0002
const DoneCount: u16 = 0x0010
const DoneAttn: u16 = 0x0020
const DoneSrvError: u16 = 0x0100

// ENVCHANGE subtypes (MS-TDS 2.2.7.8).
const EnvDatabase: u8 = 1
const EnvPacketSize: u8 = 4
const EnvSqlCollation: u8 = 7
const EnvBeginTrans: u8 = 8
const EnvCommitTrans: u8 = 9
const EnvRollbackTrans: u8 = 10
const EnvEnlistDtc: u8 = 11
const EnvDefectTrans: u8 = 12
const EnvResetConnTx: u8 = 17
const EnvResetConn: u8 = 18
const EnvRouting: u8 = 20

// Default UTF-16 collation bytes (Latin1_General_CI_AS, LCID 0x0409).
const DefaultCollation: [5]u8 = [0x09, 0x04, 0xD0, 0x00, 0x34]

// Mutable session state updated by ENVCHANGE tokens.
struct SessionState {
    packet_size: int
    tx_desc: u64
    collation: [5]u8
    database_changed: bool
    new_database: str
    routed: bool
    routed_host: str
    routed_port: u16
}

// Decoded LOGINACK (0xAD) metadata.
struct LoginAckInfo {
    tds_version: u32
    prog_name: str
    prog_version: [4]u8
}

// Result of decoding one full TDS 0x04 TABULAR_RESULT token stream.
struct DecodedResponse {
    results: []ResultSet
    rows_affected: i64
    info: []ServerInfo
    first_error: ?ServerError
    login_ack: ?LoginAckInfo
    sspi_token: ?[]u8
    return_status: ?i32
    return_params: []ReturnParam
    saw_done_attn: bool
    saw_done_error: bool
    saw_final_done: bool
}

// Bounds-checked cursor over a TDS token stream.
struct TokReader {
    data: []u8
    pos: int
}

TokReader.Rem(&self): int {
    return self.data.Len() - self.pos
}

TokReader.ReadU8(mut self): Error!u8 {
    if self.pos >= self.data.Len() {
        fail Protocol(detail: "unexpected end of TDS token stream reading u8")
    }
    v := self.data[self.pos]
    self.pos += 1
    return v
}

TokReader.ReadU16LE(mut self): Error!u16 {
    if self.pos + 2 > self.data.Len() {
        fail Protocol(detail: "unexpected end of TDS token stream reading u16")
    }
    v := GetU16LE(self.data, self.pos)
    self.pos += 2
    return v
}

TokReader.ReadU32LE(mut self): Error!u32 {
    if self.pos + 4 > self.data.Len() {
        fail Protocol(detail: "unexpected end of TDS token stream reading u32")
    }
    v := GetU32LE(self.data, self.pos)
    self.pos += 4
    return v
}

TokReader.ReadU32BE(mut self): Error!u32 {
    if self.pos + 4 > self.data.Len() {
        fail Protocol(detail: "unexpected end of TDS token stream reading u32 BE")
    }
    v := GetU32BE(self.data, self.pos)
    self.pos += 4
    return v
}

TokReader.ReadU64LE(mut self): Error!u64 {
    if self.pos + 8 > self.data.Len() {
        fail Protocol(detail: "unexpected end of TDS token stream reading u64")
    }
    v := GetU64LE(self.data, self.pos)
    self.pos += 8
    return v
}

// Advances by n bytes and returns the start offset into data (no borrow of r!).
TokReader.TakeRange(mut self, n: int): Error!int {
    if n < 0 || self.pos + n > self.data.Len() {
        fail Protocol(detail: "unexpected end of TDS token stream reading bytes")
    }
    start := self.pos
    self.pos += n
    return start
}

TokReader.Skip(mut self, n: int): Error!void {
    _ = try self.TakeRange(n)
}

TokReader.ReadBVarChar(mut self, a: &Arena): Error!str from a {
    cch := int(try self.ReadU8())
    n := cch * 2
    start := try self.TakeRange(n)
    return try DecodeUtf16LE(a, self.data[start..start + n])
}

TokReader.ReadUsVarChar(mut self, a: &Arena): Error!str from a {
    cch := int(try self.ReadU16LE())
    n := cch * 2
    start := try self.TakeRange(n)
    return try DecodeUtf16LE(a, self.data[start..start + n])
}

// Decodes TYPE_INFO for one column or RETURNVALUE parameter.
DecodeTypeInfo(r: mut TokReader, a: &Arena, col: mut Column): Error!void {
    tid := try r.ReadU8()
    col.tds_type = tid
    col.max_len = 0
    col.precision = 0
    col.scale = 0
    col.is_plp = false
    col.collation = DefaultCollation

    match tid {
        TdsNull | TdsInt1 | TdsBit | TdsInt2 | TdsInt4 | TdsInt8 | TdsFlt4 | TdsFlt8 | TdsDateTime4 | TdsDateTime | TdsMoney4 | TdsMoney | TdsDate {
            return
        }
        TdsGuid | TdsIntN | TdsBitN | TdsFltN | TdsMoneyN | TdsDateTimeN | TdsVarBinLegacy | TdsBinLegacy | TdsVarCharLegacy | TdsCharLegacy {
            col.max_len = int(try r.ReadU8())
            if tid == TdsDateTimeN && col.max_len != 4 && col.max_len != 8 {
                fail Protocol(detail: "invalid DATETIMN metadata length")
            }
            return
        }
        TdsTime | TdsDateTime2 | TdsDateTimeOffset {
            col.scale = try r.ReadU8()
            if col.scale > 7 {
                fail Protocol(detail: "TDS temporal scale > 7")
            }
            return
        }
        TdsDecimalN | TdsNumericN | TdsDecimalLegacy | TdsNumericLegacy {
            col.max_len = int(try r.ReadU8())
            col.precision = try r.ReadU8()
            col.scale = try r.ReadU8()
            if col.precision > 38 || col.scale > col.precision {
                fail Protocol(detail: "TDS decimal precision/scale out of bounds")
            }
            return
        }
        TdsBigVarBin | TdsBigBin {
            ml := try r.ReadU16LE()
            col.max_len = int(ml)
            col.is_plp = tid == TdsBigVarBin && ml == 0xFFFF
            return
        }
        TdsBigVarChar | TdsBigChar | TdsNVarChar | TdsNChar {
            ml := try r.ReadU16LE()
            col.max_len = int(ml)
            col.is_plp = (tid == TdsBigVarChar || tid == TdsNVarChar) && ml == 0xFFFF
            off := try r.TakeRange(5)
            for k in 0..5 {
                col.collation[k] = r.data[off + k]
            }
            return
        }
        TdsText | TdsNText | TdsImage {
            col.max_len = int(try r.ReadU32LE())
            if tid == TdsText || tid == TdsNText {
                off := try r.TakeRange(5)
                for k in 0..5 {
                    col.collation[k] = r.data[off + k]
                }
            }
            parts := int(try r.ReadU8())
            for _ in 0..parts {
                _ = try r.ReadUsVarChar(a)
            }
            return
        }
        TdsXml {
            col.is_plp = true
            schema_present := try r.ReadU8()
            if schema_present != 0 {
                _ = try r.ReadBVarChar(a)
                _ = try r.ReadBVarChar(a)
                _ = try r.ReadUsVarChar(a)
            }
            return
        }
        TdsSsVariant {
            col.max_len = int(try r.ReadU32LE())
            return
        }
        _ {
            fail Protocol(detail: "unsupported TDS column type ID")
        }
    }
}

// Decodes a PLP (Partially Length-Prefixed) payload into a byte slice in a, or none for PLP_NULL.
DecodePlp(r: mut TokReader, a: &Arena, limits: Limits): Error!?[]u8 from a {
    total_len := try r.ReadU64LE()
    if total_len == 0xFFFF_FFFF_FFFF_FFFF {
        return none
    }
    lim := EffectiveLimits(limits)
    var acc := List[u8].New(a)
    for {
        chunk_len := try r.ReadU32LE()
        if chunk_len == 0 {
            break
        }
        clen := int(chunk_len)
        if acc.Len() + clen > lim.max_message_bytes {
            fail Protocol(detail: "PLP payload exceeds max_message_bytes")
        }
        off := try r.TakeRange(clen)
        try PushBytes(mut acc, r.data[off..off + clen])
    }
    return some(acc.Done()[..])
}

// Decodes a fixed-width or variable-length value for column `col` into a.
DecodeColValue(r: mut TokReader, a: &Arena, col: &Column, limits: Limits): Error!Value from a {
    tid := col.tds_type
    match tid {
        TdsNull {
            return Value.Null
        }
        TdsBit {
            return Value.Bool(v: try r.ReadU8() != 0)
        }
        TdsBitN {
            n := int(try r.ReadU8())
            if n == 0 {
                return Value.Null
            }
            if n != 1 {
                fail Protocol(detail: "invalid BITN length")
            }
            return Value.Bool(v: try r.ReadU8() != 0)
        }
        TdsInt1 {
            return Value.U8(v: try r.ReadU8())
        }
        TdsInt2 {
            return Value.I16(v: Trunc[i16](try r.ReadU16LE()))
        }
        TdsInt4 {
            return Value.I32(v: Trunc[i32](try r.ReadU32LE()))
        }
        TdsInt8 {
            return Value.I64(v: Trunc[i64](try r.ReadU64LE()))
        }
        TdsIntN {
            n := int(try r.ReadU8())
            return match n {
                0 { Value.Null }
                1 { Value.U8(v: try r.ReadU8()) }
                2 { Value.I16(v: Trunc[i16](try r.ReadU16LE())) }
                4 { Value.I32(v: Trunc[i32](try r.ReadU32LE())) }
                8 { Value.I64(v: Trunc[i64](try r.ReadU64LE())) }
                _ { fail Protocol(detail: "invalid INTN length") }
            }
        }
        TdsFlt4 {
            return Value.F32(v: f32.FromBits(try r.ReadU32LE()))
        }
        TdsFlt8 {
            return Value.F64(v: f64.FromBits(try r.ReadU64LE()))
        }
        TdsFltN {
            n := int(try r.ReadU8())
            return match n {
                0 { Value.Null }
                4 { Value.F32(v: f32.FromBits(try r.ReadU32LE())) }
                8 { Value.F64(v: f64.FromBits(try r.ReadU64LE())) }
                _ { fail Protocol(detail: "invalid FLTN length") }
            }
        }
        TdsMoney4 {
            v := Trunc[i32](try r.ReadU32LE())
            return Value.Decimal(v: try FormatMoneyScaled(a, i64(v)))
        }
        TdsMoney {
            // TDS MONEY is high i32 LE first, low u32 LE second!
            hi := Trunc[i32](try r.ReadU32LE())
            lo := try r.ReadU32LE()
            combined := (i64(hi) << 32) | i64(lo)
            return Value.Decimal(v: try FormatMoneyScaled(a, combined))
        }
        TdsMoneyN {
            n := int(try r.ReadU8())
            if n == 0 {
                return Value.Null
            }
            if n == 4 {
                v := Trunc[i32](try r.ReadU32LE())
                return Value.Decimal(v: try FormatMoneyScaled(a, i64(v)))
            }
            if n == 8 {
                hi := Trunc[i32](try r.ReadU32LE())
                lo := try r.ReadU32LE()
                combined := (i64(hi) << 32) | i64(lo)
                return Value.Decimal(v: try FormatMoneyScaled(a, combined))
            }
            fail Protocol(detail: "invalid MONEYN length")
        }
        TdsDecimalN | TdsNumericN | TdsDecimalLegacy | TdsNumericLegacy {
            n := int(try r.ReadU8())
            if n == 0 {
                return Value.Null
            }
            if n != 5 && n != 9 && n != 13 && n != 17 {
                fail Protocol(detail: "invalid DECIMALN length")
            }
            sign := try r.ReadU8()
            nwords := (n - 1) / 4
            var words: [4]u32 = [0, 0, 0, 0]
            for i in 0..nwords {
                words[i] = try r.ReadU32LE()
            }
            s := try FormatDecimal128(a, sign, col.scale, words)
            return Value.Decimal(v: s)
        }
        TdsGuid {
            n := int(try r.ReadU8())
            if n == 0 {
                return Value.Null
            }
            if n != 16 {
                fail Protocol(detail: "invalid GUID length")
            }
            off := try r.TakeRange(16)
            var wire: [16]u8 = [0; 16]
            (mut wire[..]).CopyFrom(r.data[off..off + 16])
            return Value.Uuid(v: SwapUuidEndian(wire))
        }
        TdsDate {
            n := int(try r.ReadU8())
            if n == 0 {
                return Value.Null
            }
            if n != 3 {
                fail Protocol(detail: "invalid DATE length")
            }
            off := try r.TakeRange(3)
            days := u32(r.data[off]) | (u32(r.data[off + 1]) << 8) | (u32(r.data[off + 2]) << 16)
            return Value.Date(v: try TdsDaysToSqlDate(days))
        }
        TdsTime {
            n := int(try r.ReadU8())
            if n == 0 {
                return Value.Null
            }
            if n < 3 || n > 5 {
                fail Protocol(detail: "invalid TIME length")
            }
            off := try r.TakeRange(n)
            return Value.Time(v: try DecodeTdsTime(r.data[off..off + n], col.scale))
        }
        TdsDateTime2 {
            n := int(try r.ReadU8())
            if n == 0 {
                return Value.Null
            }
            if n < 6 || n > 8 {
                fail Protocol(detail: "invalid DATETIME2 length")
            }
            tlen := n - 3
            toff := try r.TakeRange(tlen)
            doff := try r.TakeRange(3)
            tm := try DecodeTdsTime(r.data[toff..toff + tlen], col.scale)
            days := u32(r.data[doff]) | (u32(r.data[doff + 1]) << 8) | (u32(r.data[doff + 2]) << 16)
            d := try TdsDaysToSqlDate(days)
            return Value.DateTime2(v: SqlDateTime2(
                year: d.year,
                month: d.month,
                day: d.day,
                hour: tm.hour,
                minute: tm.minute,
                second: tm.second,
                nanos: tm.nanos,
                scale: col.scale,
            ))
        }
        TdsDateTimeOffset {
            n := int(try r.ReadU8())
            if n == 0 {
                return Value.Null
            }
            if n < 8 || n > 10 {
                fail Protocol(detail: "invalid DATETIMEOFFSET length")
            }
            tlen := n - 5
            toff := try r.TakeRange(tlen)
            doff := try r.TakeRange(3)
            off_min := Trunc[i16](try r.ReadU16LE())
            tm := try DecodeTdsTime(r.data[toff..toff + tlen], col.scale)
            days := u32(r.data[doff]) | (u32(r.data[doff + 1]) << 8) | (u32(r.data[doff + 2]) << 16)
            utc_d := try TdsDaysToSqlDate(days)
            // TDS stores UTC date+time; add offset_minutes to obtain local civil wall time.
            loc := try ShiftCivilMinutes(
                utc_d.year,
                utc_d.month,
                utc_d.day,
                tm.hour,
                tm.minute,
                tm.second,
                i32(off_min),
            )
            return Value.DateTimeOffset(v: SqlDateTimeOffset(
                year: loc.date.year,
                month: loc.date.month,
                day: loc.date.day,
                hour: loc.hour,
                minute: loc.minute,
                second: loc.second,
                nanos: tm.nanos,
                scale: col.scale,
                offset_minutes: off_min,
            ))
        }
        TdsDateTime4 {
            days := try r.ReadU16LE()
            mins := try r.ReadU16LE()
            return Value.DateTime2(v: try DecodeSmallDateTime(days, mins))
        }
        TdsDateTime {
            days := Trunc[i32](try r.ReadU32LE())
            ticks := try r.ReadU32LE()
            return Value.DateTime2(v: try DecodeLegacyDateTime(days, ticks))
        }
        TdsDateTimeN {
            n := int(try r.ReadU8())
            if n == 0 {
                return Value.Null
            }
            if n != col.max_len {
                fail Protocol(detail: "DATETIMN length does not match column")
            }
            if n == 4 {
                days := try r.ReadU16LE()
                mins := try r.ReadU16LE()
                return Value.DateTime2(v: try DecodeSmallDateTime(days, mins))
            }
            if n == 8 {
                days := Trunc[i32](try r.ReadU32LE())
                ticks := try r.ReadU32LE()
                return Value.DateTime2(v: try DecodeLegacyDateTime(days, ticks))
            }
            fail Protocol(detail: "invalid DATETIMN length")
        }
        TdsNVarChar | TdsNChar | TdsXml {
            if col.is_plp {
                b := try DecodePlp(r, a, limits) else return Value.Null
                return Value.Str(v: try DecodeUtf16LE(a, b))
            }
            blen := try r.ReadU16LE()
            if blen == 0xFFFF {
                return Value.Null
            }
            off := try r.TakeRange(int(blen))
            return Value.Str(v: try DecodeUtf16LE(a, r.data[off..off + int(blen)]))
        }
        TdsBigVarChar | TdsBigChar {
            if col.is_plp {
                b := try DecodePlp(r, a, limits) else return Value.Null
                return Value.Str(v: try DecodeVarcharBytes(a, b))
            }
            blen := try r.ReadU16LE()
            if blen == 0xFFFF {
                return Value.Null
            }
            off := try r.TakeRange(int(blen))
            return Value.Str(v: try DecodeVarcharBytes(a, r.data[off..off + int(blen)]))
        }
        TdsBigVarBin | TdsBigBin {
            if col.is_plp {
                b := try DecodePlp(r, a, limits) else return Value.Null
                return Value.Bytes(v: b)
            }
            blen := try r.ReadU16LE()
            if blen == 0xFFFF {
                return Value.Null
            }
            n := int(blen)
            off := try r.TakeRange(n)
            dst := try a.Slice[u8](n)
            dst.CopyFrom(r.data[off..off + n])
            return Value.Bytes(v: dst[..])
        }
        TdsVarBinLegacy | TdsBinLegacy {
            n := int(try r.ReadU8())
            if n == 0 {
                return Value.Null
            }
            off := try r.TakeRange(n)
            dst := try a.Slice[u8](n)
            dst.CopyFrom(r.data[off..off + n])
            return Value.Bytes(v: dst[..])
        }
        TdsVarCharLegacy | TdsCharLegacy {
            n := int(try r.ReadU8())
            if n == 0 {
                return Value.Null
            }
            off := try r.TakeRange(n)
            return Value.Str(v: try DecodeVarcharBytes(a, r.data[off..off + n]))
        }
        TdsText | TdsNText | TdsImage {
            tp_len := int(try r.ReadU8())
            if tp_len == 0 {
                return Value.Null
            }
            try r.Skip(tp_len + 8)
            dlen := int(try r.ReadU32LE())
            if dlen > EffectiveLimits(limits).max_message_bytes {
                fail Protocol(detail: "LOB column exceeds max_message_bytes")
            }
            off := try r.TakeRange(dlen)
            raw := r.data[off..off + dlen]
            if tid == TdsNText {
                return Value.Str(v: try DecodeUtf16LE(a, raw))
            }
            if tid == TdsText {
                return Value.Str(v: try DecodeVarcharBytes(a, raw))
            }
            dst := try a.Slice[u8](dlen)
            dst.CopyFrom(raw)
            return Value.Bytes(v: dst[..])
        }
        TdsSsVariant {
            total := int(try r.ReadU32LE())
            if total == 0 {
                return Value.Null
            }
            off := try r.TakeRange(total)
            dst := try a.Slice[u8](total)
            dst.CopyFrom(r.data[off..off + total])
            return Value.Bytes(v: dst[..])
        }
        _ {
            fail Protocol(detail: "unsupported TDS column value type")
        }
    }
}

// SMALLDATETIME counts whole minutes from midnight.
DecodeSmallDateTime(days: u16, mins: u16): Protocol!SqlDateTime2 {
    if mins >= 1440 {
        fail Protocol(detail: "SMALLDATETIME minute outside a day")
    }
    d := try SqlDateFromDays(i64(days) - Days1900To1970)
    return SqlDateTime2(
        year: d.year,
        month: d.month,
        day: d.day,
        hour: Trunc[u8](mins / 60),
        minute: Trunc[u8](mins % 60),
        ..zero
    )
}

// Decodes SQL Server legacy DATETIME (days since 1900-01-01 + 1/300s ticks).
DecodeLegacyDateTime(days: i32, ticks: u32): Protocol!SqlDateTime2 {
    d := try SqlDateFromDays(i64(days) - Days1900To1970)
    if d.year < 1753 {
        fail Protocol(detail: "DATETIME before 1753-01-01")
    }
    if ticks >= 25_920_000 {
        fail Protocol(detail: "DATETIME tick outside a day")
    }
    total_ms := (u64(ticks) * 1000 + 150) / 300
    total_sec := total_ms / 1000
    ms := Trunc[u32](total_ms % 1000)
    return SqlDateTime2(
        year: d.year,
        month: d.month,
        day: d.day,
        hour: Trunc[u8](total_sec / 3600),
        minute: Trunc[u8]((total_sec / 60) % 60),
        second: Trunc[u8](total_sec % 60),
        nanos: ms * 1_000_000,
        scale: 3,
    )
}

// Decodes ENVCHANGE (0xE3) and updates SessionState.
DecodeEnvChange(r: mut TokReader, a: &Arena into st, st: mut SessionState): Error!void {
    elen := int(try r.ReadU16LE())
    off := try r.TakeRange(elen)
    payload := r.data[off..off + elen]
    if payload.Len() == 0 {
        return
    }
    var er := TokReader(data: payload, pos: 0)
    etype := try er.ReadU8()
    match etype {
        EnvDatabase {
            new_db := try er.ReadBVarChar(a)
            st.database_changed = true
            st.new_database = new_db
        }
        EnvPacketSize {
            new_ps_str := try er.ReadBVarChar(a)
            ps := new_ps_str.ParseInt() else return
            if ps >= 512 && ps <= i64(TdsMaxPacketHard) {
                st.packet_size = int(ps)
            }
        }
        EnvSqlCollation {
            nlen := int(try er.ReadU8())
            if nlen == 5 {
                coff := try er.TakeRange(5)
                for i in 0..5 {
                    st.collation[i] = er.data[coff + i]
                }
            }
        }
        EnvBeginTrans {
            nlen := int(try er.ReadU8())
            if nlen == 8 {
                st.tx_desc = try er.ReadU64LE()
            }
        }
        EnvCommitTrans | EnvRollbackTrans | EnvDefectTrans {
            st.tx_desc = 0
        }
        EnvEnlistDtc | EnvResetConnTx {
            nlen := int(try er.ReadU8())
            if nlen == 8 {
                st.tx_desc = try er.ReadU64LE()
            } else {
                st.tx_desc = 0
            }
        }
        EnvRouting {
            val_len := int(try er.ReadU16LE())
            if val_len >= 5 {
                proto := try er.ReadU8()
                port := try er.ReadU16LE()
                host := try er.ReadUsVarChar(a)
                if proto == 0 && host.Len() > 0 && port > 0 {
                    if host.Len() > 255 {
                        fail Protocol(detail: "ENVCHANGE routing hostname exceeds 255 bytes")
                    }
                    st.routed = true
                    st.routed_host = host
                    st.routed_port = port
                }
            }
        }
        _ {}
    }
}

// Decodes a complete TDS 7.4 token stream from a reassembled 0x04 message.
DecodeTokenStream(
    a: &Arena into st,
    data: []u8,
    limits: Limits,
    st: mut SessionState,
): Error!DecodedResponse from a {
    lim := EffectiveLimits(limits)
    var r := TokReader(data, pos: 0)
    var results := List[ResultSet].New(a)
    var cur_cols: []Column = &EmptyCols
    var has_cur_set := false
    var cur_rows := List[Row].New(a)
    var cur_affected: i64 = 0
    var total_affected: i64 = 0
    var info_list := List[ServerInfo].New(a)
    var ret_params := List[ReturnParam].New(a)
    var first_error: ?ServerError = none
    var login_ack: ?LoginAckInfo = none
    var sspi_token: ?[]u8 = none
    var return_status: ?i32 = none
    var saw_done_attn := false
    var saw_done_error := false
    var saw_final_done := false

    for r.Rem() > 0 {
        tok := try r.ReadU8()
        match tok {
            TokColMetadata {
                if has_cur_set {
                    try results.Push(ResultSet(
                        cols: cur_cols,
                        rows: cur_rows.Done()[..],
                        rows_affected: cur_affected,
                    ))
                    cur_rows = List[Row].New(a)
                    cur_affected = 0
                    has_cur_set = false
                }
                count := try r.ReadU16LE()
                if count == 0xFFFF {
                    cur_cols = &EmptyCols
                    continue
                }
                ncols := int(count)
                if ncols > lim.max_columns {
                    fail Protocol(detail: "COLMETADATA column count exceeds max_columns")
                }
                var cols := List[Column].New(a)
                for _ in 0..ncols {
                    _ = try r.ReadU32LE() // UserType
                    flags := try r.ReadU16LE()
                    var col := Column(
                        name: "",
                        tds_type: 0,
                        nullable: (flags & 0x0001) != 0,
                        max_len: 0,
                        precision: 0,
                        scale: 0,
                        is_plp: false,
                        collation: DefaultCollation,
                    )
                    try DecodeTypeInfo(mut r, a, mut col)
                    col.name = try r.ReadBVarChar(a)
                    try cols.Push(col)
                }
                cur_cols = cols.Done()[..]
                has_cur_set = true
            }
            TokRow {
                ncols := cur_cols.Len()
                var vals := List[Value].New(a)
                for i in 0..ncols {
                    try vals.Push(try DecodeColValue(mut r, a, &cur_cols[i], lim))
                }
                try cur_rows.Push(Row(cols: cur_cols, values: vals.Done()[..]))
            }
            TokNbcRow {
                ncols := cur_cols.Len()
                bm_len := (ncols + 7) / 8
                bm_off := try r.TakeRange(bm_len)
                var vals := List[Value].New(a)
                for i in 0..ncols {
                    is_null := (data[bm_off + i / 8] & (u8(1) << Trunc[u8](i % 8))) != 0
                    if is_null {
                        try vals.Push(Value.Null)
                    } else {
                        try vals.Push(try DecodeColValue(mut r, a, &cur_cols[i], lim))
                    }
                }
                try cur_rows.Push(Row(cols: cur_cols, values: vals.Done()[..]))
            }
            TokDone | TokDoneProc | TokDoneInProc {
                status := try r.ReadU16LE()
                _ = try r.ReadU16LE() // CurCmd
                rc := Trunc[i64](try r.ReadU64LE())
                if (status & DoneCount) != 0 {
                    cur_affected = rc
                    total_affected += rc
                }
                if (status & DoneAttn) != 0 {
                    saw_done_attn = true
                }
                if (status & DoneError) != 0 || (status & DoneSrvError) != 0 {
                    saw_done_error = true
                }
                if has_cur_set {
                    try results.Push(ResultSet(
                        cols: cur_cols,
                        rows: cur_rows.Done()[..],
                        rows_affected: cur_affected,
                    ))
                    cur_rows = List[Row].New(a)
                    cur_cols = &EmptyCols
                    cur_affected = 0
                    has_cur_set = false
                }
                if (tok == TokDone || tok == TokDoneProc) && (status & DoneMore) == 0 {
                    saw_final_done = true
                }
            }
            TokError {
                _ = try r.ReadU16LE() // Token length
                number := Trunc[i32](try r.ReadU32LE())
                state := try r.ReadU8()
                class := try r.ReadU8()
                var sc := try a.Sub()
                message := r.ReadUsVarChar(&sc) else e {
                    sc.Free()
                    fail e
                }
                server := r.ReadBVarChar(&sc) else e {
                    sc.Free()
                    fail e
                }
                proc := r.ReadBVarChar(&sc) else e {
                    sc.Free()
                    fail e
                }
                line := r.ReadU32LE() else e {
                    sc.Free()
                    fail e
                }
                if first_error.IsNone() {
                    first_error = some(MakeServerError(
                        number,
                        state,
                        class,
                        message,
                        server,
                        proc,
                        Trunc[i32](line),
                    ))
                }
                sc.Free()
            }
            TokInfo {
                _ = try r.ReadU16LE() // Token length
                number := Trunc[i32](try r.ReadU32LE())
                state := try r.ReadU8()
                class := try r.ReadU8()
                message := try r.ReadUsVarChar(a)
                server := try r.ReadBVarChar(a)
                proc := try r.ReadBVarChar(a)
                line := Trunc[i32](try r.ReadU32LE())
                try info_list.Push(ServerInfo(
                    number,
                    state,
                    class,
                    message,
                    server,
                    proc,
                    line,
                ))
            }
            TokEnvChange {
                try DecodeEnvChange(mut r, a, st)
            }
            TokLoginAck {
                llen := int(try r.ReadU16LE())
                loff := try r.TakeRange(llen)
                var lr := TokReader(data: data[loff..loff + llen], pos: 0)
                _ = try lr.ReadU8() // Interface
                tds_ver := try lr.ReadU32BE()
                prog_name := try lr.ReadBVarChar(a)
                var prog_ver: [4]u8 = [0; 4]
                if lr.Rem() >= 4 {
                    voff := try lr.TakeRange(4)
                    (mut prog_ver[..]).CopyFrom(lr.data[voff..voff + 4])
                }
                login_ack = some(LoginAckInfo(
                    tds_version: tds_ver,
                    prog_name,
                    prog_version: prog_ver,
                ))
            }
            TokSspi {
                slen := int(try r.ReadU16LE())
                soff := try r.TakeRange(slen)
                copy := try a.Slice[u8](slen)
                copy.CopyFrom(data[soff..soff + slen])
                sspi_token = some(copy[..])
            }
            TokReturnStatus {
                return_status = some(Trunc[i32](try r.ReadU32LE()))
            }
            TokReturnValue {
                ordinal := try r.ReadU16LE()
                name := try r.ReadBVarChar(a)
                status := try r.ReadU8()
                _ = try r.ReadU32LE() // UserType
                flags := try r.ReadU16LE()
                var col := Column(
                    name,
                    tds_type: 0,
                    nullable: (flags & 0x0001) != 0,
                    max_len: 0,
                    precision: 0,
                    scale: 0,
                    is_plp: false,
                    collation: DefaultCollation,
                )
                try DecodeTypeInfo(mut r, a, mut col)
                val := try DecodeColValue(mut r, a, &col, lim)
                try ret_params.Push(ReturnParam(ordinal, name, status, value: val))
            }
            TokOrder | TokTabName | TokColInfo {
                skip_len := int(try r.ReadU16LE())
                try r.Skip(skip_len)
            }
            TokSessionState | TokFedAuthInfo {
                skip_len := int(try r.ReadU32LE())
                try r.Skip(skip_len)
            }
            TokFeatureExtAck {
                for {
                    fid := try r.ReadU8()
                    if fid == 0xFF {
                        break
                    }
                    flen := int(try r.ReadU32LE())
                    try r.Skip(flen)
                }
            }
            _ {
                fail Protocol(detail: "unknown TDS token in server response")
            }
        }
    }

    if has_cur_set {
        try results.Push(ResultSet(
            cols: cur_cols,
            rows: cur_rows.Done()[..],
            rows_affected: cur_affected,
        ))
    }

    return DecodedResponse(
        results: results.Done()[..],
        rows_affected: total_affected,
        info: info_list.Done()[..],
        first_error,
        login_ack,
        sspi_token,
        return_status,
        return_params: ret_params.Done()[..],
        saw_done_attn,
        saw_done_error,
        saw_final_done,
    )
}
