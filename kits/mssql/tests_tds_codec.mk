// Why: every wire encoding detail in TDS 7.4/8.0 (password obfuscation,
// PRELOGIN, LOGIN7, mixed-endian GUID, 128-bit DECIMAL, MONEY, DATE/DATETIME2/
// DATETIMEOFFSET, NBCROW bitmaps, PLP chunks, URL parsing) must be proven exact
// offline without requiring a network server.
//
// What: comprehensive offline unit tests for kits/mssql codecs, parsers, and
// error classification helpers.
//
// How: constructs golden TDS wire payloads in pure safe Mk and verifies exact
// round-trips and bounds/error rejection.

import std.mem
import std.uuid

test "TDS LOGIN7 password obfuscation golden bytes" (sys: &System) {
    a := sys.arena
    // 'a' (0x61, 0x00) -> swap nibbles (0x16, 0x00) -> XOR 0xA5 -> (0xB3, 0xA5).
    obf_a := ObfuscatePassword(a, "a").Must()
    Assert(obf_a.Len() == 2)
    Assert(obf_a[0] == 0xB3 && obf_a[1] == 0xA5)

    // Empty password -> empty slice.
    obf_empty := ObfuscatePassword(a, "").Must()
    Assert(obf_empty.Len() == 0)

    // ASCII "SQL!" -> 'S'(0x53)->0x35^0xA5=0x90, 'Q'(0x51)->0x15^0xA5=0xB0,
    // 'L'(0x4C)->0xC4^0xA5=0x61, '!'(0x21)->0x12^0xA5=0xB7.
    obf_sql := ObfuscatePassword(a, "SQL!").Must()
    Assert(obf_sql.Len() == 8)
    Assert(obf_sql[0] == 0x90 && obf_sql[1] == 0xA5)
    Assert(obf_sql[2] == 0xB0 && obf_sql[3] == 0xA5)
    Assert(obf_sql[4] == 0x61 && obf_sql[5] == 0xA5)
    Assert(obf_sql[6] == 0xB7 && obf_sql[7] == 0xA5)

    // Surrogate-pair emoji (U+1F680 -> 0xD83D, 0xDE80 -> 4 bytes).
    obf_emoji := ObfuscatePassword(a, "🚀").Must()
    Assert(obf_emoji.Len() == 4)
}

test "TDS PRELOGIN encode and parse round-trip" (sys: &System) {
    a := sys.arena
    pl := EncodePrelogin(a, EncNotSup, "SQLEXPRESS").Must()
    resp := ParsePrelogin(pl).Must()
    Assert(resp.encryption == EncNotSup)
    Assert(resp.mars == 0)

    pl_on := EncodePrelogin(a, EncOn, "").Must()
    resp_on := ParsePrelogin(pl_on).Must()
    Assert(resp_on.encryption == EncOn)

    // Truncated PRELOGIN without 0xFF terminator must fail Protocol.
    bad: [3]u8 = [0x00, 0x00, 0x10]
    _ = ParsePrelogin(&bad) else e {
        ok := match e {
            Protocol(..) { true }
            _ { false }
        }
        Assert(ok)
        return
    }
    Assert(false)
}

test "TDS LOGIN7 fixed header layout for SQL auth and SSPI auth" (sys: &System) {
    a := sys.arena
    var cfg := DefaultConfig()
    cfg.host = "db.example.com"
    cfg.user = "sa"
    cfg.password = "a"
    cfg.database = "appdb"
    cfg.read_only_intent = true

    l7 := EncodeLogin7(a, &cfg, 4096, b"").Must()
    Assert(int(GetU32LE(l7, 0)) == l7.Len())
    Assert(GetU32LE(l7, 4) == TdsVersion74)
    Assert(GetU32LE(l7, 8) == 4096)
    Assert(l7[24] == 0xE0)
    Assert(l7[25] == 0x02) // fODBC, not fIntSecurity
    Assert(l7[26] == 0x20) // fReadOnlyIntent
    // cchUserName = 2, cchPassword = 1
    Assert(GetU16LE(l7, 42) == 2)
    Assert(GetU16LE(l7, 46) == 1)
    ib_pass := int(GetU16LE(l7, 44))
    Assert(l7[ib_pass] == 0xB3 && l7[ib_pass + 1] == 0xA5)

    // SSPI mode sets fIntSecurity (0x80 | 0x02 = 0x82) and empties user/pass.
    var wcfg := LocalExpressConfig("master")
    fake_tok: [5]u8 = [0x4E, 0x54, 0x4C, 0x4D, 0x53]
    l7_sspi := EncodeLogin7(a, &wcfg, 4096, &fake_tok).Must()
    Assert(l7_sspi[25] == 0x82)
    Assert(GetU16LE(l7_sspi, 42) == 0)
    Assert(GetU16LE(l7_sspi, 46) == 0)
    Assert(GetU16LE(l7_sspi, 80) == 5)
    ib_sspi := int(GetU16LE(l7_sspi, 78))
    Assert(l7_sspi[ib_sspi] == 0x4E && l7_sspi[ib_sspi + 4] == 0x53)

    // TDS 8.0 Strict writes TDSVersion 0x0800_0000 in LOGIN7.
    var scfg := cfg
    scfg.encrypt = EncryptMode.Strict
    l7_tds8 := EncodeLogin7(a, &scfg, 4096, b"").Must()
    Assert(GetU32LE(l7_tds8, 4) == TdsVersion80)
}

test "Mixed-endian SQL Server GUID <-> RFC 4122 UUID round-trip" (sys: &System) {
    a := sys.arena
    orig_str := "6f9619ff-8b86-d011-b42d-00c04fc964ff"
    rfc := ParseUuid(orig_str).Must()
    Assert(rfc[0] == 0x6F && rfc[3] == 0xFF && rfc[4] == 0x8B && rfc[6] == 0xD0)

    wire := SwapUuidEndian(rfc)
    // Data1 LE, Data2 LE, Data3 LE, Data4 BE unchanged.
    Assert(wire[0] == 0xFF && wire[1] == 0x19 && wire[2] == 0x96 && wire[3] == 0x6F)
    Assert(wire[4] == 0x86 && wire[5] == 0x8B)
    Assert(wire[6] == 0x11 && wire[7] == 0xD0)
    Assert(wire[8] == 0xB4 && wire[15] == 0xFF)

    back := SwapUuidEndian(wire)
    Assert(FormatUuid(a, back).Must() == orig_str)
}

test "UUID text requires groups and preserves SQL Server protocol details" {
    format := "invalid UUID string format"
    for (s, detail) in [
        (s: "00112233445566778899aabbccddeeff", detail: format),
        (s: "{00112233-4455-6677-8899-aabbccddeeff}", detail: format),
        (s: "z0112233_4455-6677-8899-aabbccddeeff", detail: format),
        (s: "00112233-4455-6677-8899-aabbccddeefg", detail: "invalid hex digit in UUID"),
    ] {
        _ = ParseUuid(s) else e {
            Assert(match e {
                Protocol(detail: msg) { msg == detail }
                _ { false }
            })
            continue
        }
        Panic("expected invalid UUID")
    }
}

test "UUID RPC and row codecs transform only the first three TDS fields" (sys: &System) {
    a := sys.arena
    id := uuid.FromBytes(ParseUuid("00112233-4455-6677-8899-AABBCCDDEEFF").Must())
    param := Param.Uuid(v: id.Bytes())
    var buf := List[u8].New(a)
    try AppendRpcParam(a, mut buf, "", 0, &param, 1024)
    // No name, status zero, GUID type, maximum length, value length and 16 bytes.
    wire := b"\x00\x00\x24\x10\x10\x33\x22\x11\x00\x55\x44\x77\x66\x88\x99\xaa\xbb\xcc\xdd\xee\xff"
    got := buf.Items()
    Assert(got.Len() == wire.Len())
    for i in 0..wire.Len() {
        Assert(got[i] == wire[i])
    }
    var r := TokReader(data: wire, pos: 2, feed: none)
    var col := Column(name: "id", ..zero)
    try DecodeTypeInfo(mut r, a, mut col)
    value := try DecodeColValue(mut r, a, &col, DefaultLimits)
    Assert(r.pos == wire.Len())
    var null_reader := TokReader(data: b"\x00", pos: 0, feed: none)
    missing := try DecodeColValue(mut null_reader, a, &col, DefaultLimits)
    cols := [col, col, col]
    values := [value, Value.Uuid(v: Zero()), missing]
    row := Row(cols: &cols, values: &values)
    Assert(uuid.FromBytes(row.Uuid(0).Must()).Eq(&id))
    Assert(row.UuidStr(a, 0).Must() == "00112233-4455-6677-8899-aabbccddeeff")
    Assert(uuid.FromBytes(row.UuidOpt(1).Must().Must()).IsNil())
    Assert(row.UuidOpt(2).Must().IsNone() && row.UuidStrOpt(a, 2).Must().IsNone())
    for index in [-1, row.Len()] {
        Assert(row.IsNull(index))
        var rejected := false
        _ = row.UuidOpt(index) else e {
            rejected = match e {
                TypeMismatch(col: n, ..) { n == index }
                _ { false }
            }
        }
        Assert(rejected)
        _ = row.UuidStrOpt(a, index) else e {
            Assert(match e {
                TypeMismatch(col: n, ..) { n == index }
                _ { false }
            })
            continue
        }
        Panic("optional UUID accepted an absent column")
    }
}

test "UUID arena refusal preserves earlier output and permits retry" (sys: &System) {
    f := mem.Failing.New(sys.heap.Alloc(), 1)
    var arena := try Arena.NewIn(f.Alloc())
    defer arena.Free()
    id := ParseUuid("00112233-4455-6677-8899-aabbccddeeff").Must()
    first := try FormatUuid(&arena, id)
    for _ in 0..1_000 {
        _ = FormatUuid(&arena, id) else {
            Assert(f.Failed() == 1 && first == "00112233-4455-6677-8899-aabbccddeeff")
            Assert(FormatUuid(&arena, id).Must() == first)
            return
        }
    }
    Panic("expected arena growth")
}

test "Lossless 128-bit DECIMAL and MONEY base-10 codec" (sys: &System) {
    a := sys.arena
    cases: [6]str = [
        "0",
        "42",
        "-12345.6789",
        "0.0005",
        "-0.0000001",
        "9999999999999999999999999999999999.9999",
    ]
    for s in cases {
        d := ParseDecimalStr(s).Must()
        got := FormatDecimal128(a, if d.neg { 0 } else { 1 }, d.scale, d.words).Must()
        Assert(got == s)
    }

    // MONEY scaled by 10^-4 (positive and negative).
    Assert(FormatMoneyScaled(a, 1234567).Must() == "123.4567")
    Assert(FormatMoneyScaled(a, -50).Must() == "-0.0050")
    Assert(FormatMoneyScaled(a, 0).Must() == "0.0000")
}

test "DATE, DATETIME2, and DATETIMEOFFSET UTC shift round-trip" (sys: &System) {
    // Epoch checks: 0001-01-01 = 0, 1970-01-01 = 719162, 9999-12-31 = 3652058, 2026-06-15.
    Assert(SqlDateToTdsDays(SqlDate(year: 1, month: 1, day: 1)).Must() == 0)
    Assert(SqlDateToTdsDays(SqlDate(year: 1970, month: 1, day: 1)).Must() == 719_162)
    Assert(SqlDateToTdsDays(SqlDate(year: 9999, month: 12, day: 31)).Must() == 3_652_058)
    d2026 := SqlDate(year: 2026, month: 6, day: 15)
    back := try TdsDaysToSqlDate(SqlDateToTdsDays(d2026).Must())
    Assert(back.year == 2026 && back.month == 6 && back.day == 15)

    // Out-of-range and invalid calendar dates must fail Protocol instead of clamping.
    bad_dates: [4]SqlDate = [
        SqlDate(year: 0, month: 12, day: 31),
        SqlDate(year: 10_000, month: 1, day: 1),
        SqlDate(year: 2026, month: 2, day: 30),
        SqlDate(year: 2026, month: 13, day: 1),
    ]
    for bd in bad_dates {
        var rejected := false
        _ = SqlDateToTdsDays(bd) else e {
            rejected = match e {
                Protocol(..) { true }
                _ { false }
            }
        }
        Assert(rejected)
    }

    // Cross-midnight UTC shift: 2026-06-15 01:30:00 +04:00 -> UTC 2026-06-14 21:30:00.
    utc := try ShiftCivilMinutes(2026, 6, 15, 1, 30, 0, -240)
    Assert(utc.date.year == 2026 && utc.date.month == 6 && utc.date.day == 14)
    Assert(utc.hour == 21 && utc.minute == 30 && utc.second == 0)
    // Shift back +240 -> original local wall time.
    loc := try ShiftCivilMinutes(
        utc.date.year,
        utc.date.month,
        utc.date.day,
        utc.hour,
        utc.minute,
        utc.second,
        240,
    )
    Assert(loc.date.year == 2026 && loc.date.month == 6 && loc.date.day == 15)
    Assert(loc.hour == 1 && loc.minute == 30 && loc.second == 0)
}

test "NBCROW multi-byte null bitmap and PLP chunk decoding" (sys: &System) {
    a := sys.arena
    var stream := List[u8].New(a)
    // COLMETADATA: 10 columns (col 0..8 = INTN(4), col 9 = NVARCHAR(MAX) PLP).
    PushU8(mut stream, TokColMetadata).Must()
    PushU16LE(mut stream, 10).Must()
    for i in 0..9 {
        PushU32LE(mut stream, 0).Must()      // UserType
        PushU16LE(mut stream, 0x0001).Must() // Nullable
        PushU8(mut stream, TdsIntN).Must()
        PushU8(mut stream, 4).Must()
        PushU8(mut stream, 1).Must() // B_VARCHAR len 1
        PushU16LE(mut stream, Trunc[u16](b'a' + Trunc[u8](i))).Must()
    }
    // Col 9: NVARCHAR(MAX) PLP
    PushU32LE(mut stream, 0).Must()
    PushU16LE(mut stream, 0x0001).Must()
    PushU8(mut stream, TdsNVarChar).Must()
    PushU16LE(mut stream, 0xFFFF).Must() // PLP marker
    PushBytes(mut stream, &DefaultCollation).Must()
    PushU8(mut stream, 3).Must()
    _ = PushUtf16LE(a, mut stream, "txt").Must()

    // NBCROW (0xD2): null bitmap for 10 cols = 2 bytes.
    // Set odd cols (1,3,5,7) and col 8 NULL -> byte0 = 0b10101010 (0xAA), byte1 = 0b00000001 (0x01).
    PushU8(mut stream, TokNbcRow).Must()
    PushU8(mut stream, 0xAA).Must()
    PushU8(mut stream, 0x01).Must()
    // Non-null cols: 0, 2, 4, 6 (INTN len=4) + col 9 (PLP 2 chunks: "Hi" + "!").
    vals: [4]i32 = [10, 20, 30, 40]
    for v in vals {
        PushU8(mut stream, 4).Must()
        PushU32LE(mut stream, Trunc[u32](v)).Must()
    }
    // PLP unknown total len (0xFFFFFFFFFFFFFFFE) with 2 chunks.
    PushU64LE(mut stream, 0xFFFF_FFFF_FFFF_FFFE).Must()
    PushU32LE(mut stream, 4).Must() // "Hi" = 4 UTF-16LE bytes
    _ = PushUtf16LE(a, mut stream, "Hi").Must()
    PushU32LE(mut stream, 2).Must() // "!" = 2 UTF-16LE bytes
    _ = PushUtf16LE(a, mut stream, "!").Must()
    PushU32LE(mut stream, 0).Must() // PLP terminator

    // Second NBCROW: col 9 is non-null bit (0), value is PLP_NULL (0xFFFFFFFFFFFFFFFF).
    PushU8(mut stream, TokNbcRow).Must()
    PushU8(mut stream, 0xFF).Must()                     // cols 0..7 all NULL
    PushU8(mut stream, 0x01).Must()                     // col 8 NULL, col 9 not-bitmap-null
    PushU64LE(mut stream, 0xFFFF_FFFF_FFFF_FFFF).Must() // PLP_NULL

    // DONE
    PushU8(mut stream, TokDone).Must()
    PushU16LE(mut stream, DoneCount).Must()
    PushU16LE(mut stream, 0xC1).Must()
    PushU64LE(mut stream, 2).Must()

    var st := SessionState(
        packet_size: 4096,
        tx_desc: 0,
        collation: DefaultCollation,
        database_changed: false,
        new_database: "",
        routed: false,
        routed_host: "",
        routed_port: 0,
    )
    dec := DecodeTokenStream(a, stream.Done()[..], DefaultLimits, mut st).Must()
    Assert(dec.results.Len() == 1)
    Assert(dec.results[0].rows.Len() == 2)

    r0 := dec.results[0].rows[0]
    Assert(r0.I32(0).Must() == 10)
    Assert(r0.IsNull(1))
    Assert(r0.I32(2).Must() == 20)
    Assert(r0.IsNull(3))
    Assert(r0.I32(4).Must() == 30)
    Assert(r0.IsNull(5))
    Assert(r0.I32(6).Must() == 40)
    Assert(r0.IsNull(7))
    Assert(r0.IsNull(8))
    Assert(r0.Str(9).Must() == "Hi!")
    Assert(r0.ColIndex("TXT").Must() == 9)

    r1 := dec.results[0].rows[1]
    Assert(r1.IsNull(0) && r1.IsNull(8) && r1.IsNull(9))
}

test "ParseUrl parses SQL auth, Windows integrated, instance, TLS, and Named Pipe URLs" (sys: &System) {
    a := sys.arena

    c1 := ParseUrl(
        a,
        "sqlserver://sa:MkTest%21Pass@127.0.0.1:14330/SQLEXPRESS?database=appdb&encrypt=true&trustServerCertificate=true&packetSize=8192&readOnlyIntent=true&connectionTimeout=15",
    ).Must()
    Assert(c1.host == "127.0.0.1")
    Assert(c1.port == 14330)
    Assert(c1.user == "sa")
    Assert(c1.password == "MkTest!Pass")
    Assert(c1.instance == "SQLEXPRESS")
    Assert(c1.database == "appdb")
    Assert(c1.encrypt == EncryptMode.Require)
    Assert(c1.trust_server_certificate)
    Assert(c1.packet_size == 8192)
    Assert(c1.read_only_intent)
    Assert(c1.auth == AuthMode.Sql)

    c2 := ParseUrl(
        a,
        "mssql://CORP%5Calice:secret@db.corp?integratedSecurity=true&encrypt=strict",
    ).Must()
    Assert(c2.domain == "CORP")
    Assert(c2.user == "alice")
    Assert(c2.password == "secret")
    Assert(c2.auth == AuthMode.WindowsCreds)
    Assert(c2.encrypt == EncryptMode.Strict)

    c3 := ParseUrl(
        a,
        "sqlserver://.?integratedSecurity=true&database=master&pipe=%5C%5C.%5Cpipe%5CMSSQL%24SQLEXPRESS%5Csql%5Cquery",
    ).Must()
    Assert(c3.transport == TransportKind.WinPipe)
    Assert(c3.pipe_name == "\\\\.\\pipe\\MSSQL$SQLEXPRESS\\sql\\query")
    Assert(c3.auth == AuthMode.WindowsCurrent)
    Assert(c3.encrypt == EncryptMode.Disable)

    // Literal '+' in query values must be preserved (not converted to space).
    c4 := ParseUrl(
        a,
        "sqlserver://sa:p+w@127.0.0.1:1433?database=prod+v2&appName=mk+client%20app",
    ).Must()
    Assert(c4.password == "p+w")
    Assert(c4.database == "prod+v2")
    Assert(c4.app_name == "mk+client app")

    // Invalid scheme rejected with InvalidUrl.
    _ = ParseUrl(a, "postgres://localhost/db") else e {
        ok := match e {
            InvalidUrl(..) { true }
            _ { false }
        }
        Assert(ok)
        return
    }
    Assert(false)
}

test "Error helpers classify SQL Server error codes and truncate UTF-8 safely" (sys: &System) {
    e_uniq: Error = MakeServerError(
        2627,
        1,
        14,
        "Violation of PRIMARY KEY constraint",
        "SRV",
        "usp_x",
        7,
    )
    Assert(ErrorNumber(&e_uniq).Must() == 2627)
    Assert(ErrorMessage(&e_uniq) == "Violation of PRIMARY KEY constraint")
    Assert(ErrorServer(&e_uniq) == "SRV")
    Assert(ErrorProc(&e_uniq) == "usp_x")
    Assert(IsUniqueViolation(&e_uniq))
    Assert(!IsForeignKeyViolation(&e_uniq))
    Assert(!IsDeadlock(&e_uniq))
    Assert(!IsTransient(&e_uniq))

    e_fk: Error = MakeServerError(547, 0, 16, "FK conflict", "SRV", "", 1)
    Assert(IsForeignKeyViolation(&e_fk))

    e_dl: Error = MakeServerError(1205, 51, 13, "Deadlock victim", "SRV", "", 3)
    Assert(IsDeadlock(&e_dl))
    Assert(IsTransient(&e_dl))
}

test "TDS decoder rejects invalid BITN length, decimal precision/scale, and >255B routing host" (sys: &System) {
    a := sys.arena
    var st := SessionState(
        packet_size: 4096,
        tx_desc: 0,
        collation: DefaultCollation,
        database_changed: false,
        new_database: "",
        routed: false,
        routed_host: "",
        routed_port: 0,
    )

    // 1. TdsBitN with wire length 2 (must be 0 or 1).
    var bad_bit := List[u8].New(a)
    PushU8(mut bad_bit, TokColMetadata).Must()
    PushU16LE(mut bad_bit, 1).Must()
    PushU32LE(mut bad_bit, 0).Must()
    PushU16LE(mut bad_bit, 1).Must()
    PushU8(mut bad_bit, TdsBitN).Must()
    PushU8(mut bad_bit, 1).Must()
    PushU8(mut bad_bit, 1).Must()
    _ = PushUtf16LE(a, mut bad_bit, "b").Must()
    PushU8(mut bad_bit, TokRow).Must()
    PushU8(mut bad_bit, 2).Must() // invalid length!
    PushU8(mut bad_bit, 1).Must()
    PushU8(mut bad_bit, 0).Must()
    var got_bit_err := false
    _ = DecodeTokenStream(a, bad_bit.Done()[..], DefaultLimits, mut st) else e {
        got_bit_err = match e {
            Protocol(..) { true }
            _ { false }
        }
    }
    Assert(got_bit_err)

    // 2. TdsDecimalN with precision 39 (> 38) and with scale > precision.
    dec_cases: [2][2]u8 = [[39, 2], [10, 12]]
    for dc in dec_cases {
        var bad_dec := List[u8].New(a)
        PushU8(mut bad_dec, TokColMetadata).Must()
        PushU16LE(mut bad_dec, 1).Must()
        PushU32LE(mut bad_dec, 0).Must()
        PushU16LE(mut bad_dec, 1).Must()
        PushU8(mut bad_dec, TdsDecimalN).Must()
        PushU8(mut bad_dec, 17).Must()
        PushU8(mut bad_dec, dc[0]).Must()
        PushU8(mut bad_dec, dc[1]).Must()
        PushU8(mut bad_dec, 1).Must()
        _ = PushUtf16LE(a, mut bad_dec, "d").Must()
        var got_dec_err := false
        _ = DecodeTokenStream(a, bad_dec.Done()[..], DefaultLimits, mut st) else e {
            got_dec_err = match e {
                Protocol(..) { true }
                _ { false }
            }
        }
        Assert(got_dec_err)
    }

    // 3. EnvRouting with 260-byte hostname (> 255) must fail Protocol.
    var long_host := Text.New(a)
    for _ in 0..260 {
        long_host.Push("a").Must()
    }
    var env := List[u8].New(a)
    PushU8(mut env, EnvRouting).Must()
    PushU16LE(mut env, Trunc[u16](5 + 260 * 2)).Must()
    PushU8(mut env, 0).Must() // protocol TCP
    PushU16LE(mut env, 1433).Must()
    PushU16LE(mut env, 260).Must()
    _ = PushUtf16LE(a, mut env, long_host.Str()).Must()
    PushU16LE(mut env, 0).Must()
    eb := env.Done()
    var tok := List[u8].New(a)
    PushU8(mut tok, TokEnvChange).Must()
    PushU16LE(mut tok, Trunc[u16](eb.Len())).Must()
    PushBytes(mut tok, eb[..]).Must()
    var got_route_err := false
    _ = DecodeTokenStream(a, tok.Done()[..], DefaultLimits, mut st) else e {
        got_route_err = match e {
            Protocol(..) { true }
            _ { false }
        }
    }
    Assert(got_route_err)

    // 4. Outgoing length validation in EncodePrelogin, EncodeLogin7, and EncodeSpExecuteSql.
    var huge := Text.New(a)
    for _ in 0..40_000 {
        huge.Push("x").Must()
    }
    var got_pl_err := false
    _ = EncodePrelogin(a, EncNotSup, huge.Str()) else e {
        got_pl_err = match e {
            Protocol(..) { true }
            _ { false }
        }
    }
    Assert(got_pl_err)

    var bad_cfg := DefaultConfig()
    bad_cfg.database = huge.Str() // 80,000 UTF-16LE bytes -> offsets >= 65536
    var got_l7_err := false
    _ = EncodeLogin7(a, &bad_cfg, 4096, b"") else e {
        got_l7_err = match e {
            Protocol(..) { true }
            _ { false }
        }
    }
    Assert(got_l7_err)

    small_lim := Limits(max_packet_bytes: 4096, max_message_bytes: 256, max_columns: 64)
    p_big: [1]Param = [Param.Str(v: huge.Str())]
    var got_rpc_err := false
    _ = EncodeSpExecuteSql(a, 0, "SELECT @p1", &p_big, small_lim) else e {
        got_rpc_err = match e {
            Protocol(..) { true }
            _ { false }
        }
    }
    Assert(got_rpc_err)
}
