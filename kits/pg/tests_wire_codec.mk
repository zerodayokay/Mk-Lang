// Why: cryptographic primitives (RFC 1321 MD5, RFC 7677 SCRAM-SHA-256,
// SASLprep), binary/text PostgreSQL codecs, URI parsing, SQLSTATE classifiers,
// and Limits DoS guards must be verified against official RFC vectors and edge
// cases offline with deterministic unit tests.
//
// What: unit test blocks covering MD5, SCRAM-SHA-256, SASLprep, binary Numeric,
// UUID, Date/Timestamp/Time, binary & text arrays, Bytea, JSONB, Row/Rows
// getters, ParseUrl, ParseServerError, SQLSTATE helpers, and StmtCache LRU.
//
// How: pure offline Mk `test` blocks exercising internal and exported helpers.

import std.encoding
import std.mem
import std.time
import std.uuid

// Helper to build a single-column binary or text Row in an Arena for codec testing.
MakeTestRow(a: &Arena, name: str, oid: u32, fmt: i16, cell: ?[]u8): Row from a {
    var cols := List[ColDesc].New(a)
    cols.Push(ColDesc(
        name: a.Dup(name).Must(),
        table_oid: 0,
        attr_num: 1,
        type_oid: oid,
        type_size: -1,
        type_mod: -1,
        format: fmt,
    )).Must()
    var cells := List[?[]u8].New(a)
    copied: ?[]u8 = match cell {
        some(raw) {
            buf := a.BytesUninit(raw.Len()).Must()
            buf.CopyFrom(raw)
            some(buf[..])
        }
        none { none }
    }
    cells.Push(copied).Must()
    return Row(cols: cols.Done()[..], cells: cells.Done()[..])
}

test "PG-MD5 RFC 1321 vectors and PostgreSQL md5 password format" (sys: &System) {
    a := sys.arena
    d0 := Md5Sum(b"")
    Assert(encoding.HexEncode(a, &d0).Must() == "d41d8cd98f00b204e9800998ecf8427e")
    d1 := Md5Sum(b"a")
    Assert(encoding.HexEncode(a, &d1).Must() == "0cc175b9c0f1b6a831c399e269772661")
    d2 := Md5Sum(b"abc")
    Assert(encoding.HexEncode(a, &d2).Must() == "900150983cd24fb0d6963f7d28e17f72")
    d3 := Md5Sum(b"message digest")
    Assert(encoding.HexEncode(a, &d3).Must() == "f96b697d7cb7938d525a2f31aaf161d0")
    d4 := Md5Sum(b"abcdefghijklmnopqrstuvwxyz")
    Assert(encoding.HexEncode(a, &d4).Must() == "c3fcd3d76192e4007dfb496cca67e13b")
    d5 := Md5Sum(b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
    Assert(encoding.HexEncode(a, &d5).Must() == "d174ab98d277d9f5a5611c2c9f419d9f")
    d6 := Md5Sum(b"12345678901234567890123456789012345678901234567890123456789012345678901234567890")
    Assert(encoding.HexEncode(a, &d6).Must() == "57edf4a22be3c955ac49da2e2107b67a")

    // PostgreSQL MD5: md5(md5("secret" + "postgres") + salt)
    var salt: [4]u8 = [0xDE, 0xAD, 0xBE, 0xEF]
    pg_md5 := PgMd5Password(a, "postgres", "secret", &salt).Must()
    Assert(pg_md5.StartsWith("md5"))
    Assert(pg_md5.Len() == 35)
    // Independently verify inner + outer hashes:
    inner := Md5Sum(b"secretpostgres")
    inner_hex := encoding.HexEncode(a, &inner).Must()
    var combined := List[u8].New(a)
    combined.Extend(inner_hex.AsBytes()).Must()
    combined.Extend(&salt).Must()
    outer := Md5Sum(combined.Done()[..])
    want := a.Fmt("md5{h}", (h: encoding.HexEncode(a, &outer).Must())).Must()
    Assert(pg_md5 == want)
}

test "PG-SCRAM RFC 7677 SCRAM-SHA-256 vector, SASLprep, and attack rejection" (sys: &System) {
    a := sys.arena

    // Official RFC 7677 section 3 test vector.
    (state: s0, client_first) := ScramBeginWithNonce(a, "user", "rOprNGfwEbeRWgbNEkqO").Must()
    Assert(client_first == "n,,n=user,r=rOprNGfwEbeRWgbNEkqO")

    var st := s0
    server_first := "r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096"
    client_final := ScramProcessServerFirst(
        a,
        mut st,
        "pencil",
        server_first,
        4096,
        1_000_000,
    ).Must()
    Assert(client_final == "c=biws,r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,p=dHzbZapWIk4jUhN+Ute9ytag9zjfMHgsqmmiz7AndVQ=")

    // Verify valid server-final signature.
    ScramVerifyServerFinal(a, mut st, "v=6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4=").Must()

    // Tampered server signature MUST fail with ScramFailed.
    (state: s1, ..) := ScramBeginWithNonce(a, "user", "rOprNGfwEbeRWgbNEkqO").Must()
    var st2 := s1
    _ = ScramProcessServerFirst(a, mut st2, "pencil", server_first, 4096, 1_000_000).Must()
    var rejected := false
    ScramVerifyServerFinal(a, mut st2, "v=7rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4=") else e {
        Assert(match e {
            ScramFailed { true }
            _ { false }
        })
        rejected = true
    }
    Assert(rejected)

    // Nonce prefix attack MUST be rejected.
    (state: s2, ..) := ScramBeginWithNonce(a, "user", "clientNonce").Must()
    var st3 := s2
    var nonce_rej := false
    _ = ScramProcessServerFirst(
        a,
        mut st3,
        "pencil",
        "r=wrongPrefixExtra,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096",
        4096,
        1_000_000,
    ) else e {
        Assert(match e {
            ScramFailed { true }
            _ { false }
        })
        nonce_rej = true
        ""
    }
    Assert(nonce_rej)

    // DoS iteration cap (max_scram_iters) MUST reject excessive server iteration counts.
    var max_rej := false
    _ = ScramProcessServerFirst(
        a,
        mut st3,
        "pencil",
        "r=clientNonceExtra,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=5000",
        4096,
        4096,
    ) else e {
        Assert(match e {
            ScramFailed { true }
            _ { false }
        })
        max_rej = true
        ""
    }
    Assert(max_rej)

    // Low iteration count below min_scram_iters MUST be rejected.
    var min_rej := false
    _ = ScramProcessServerFirst(
        a,
        mut st3,
        "pencil",
        "r=clientNonceExtra,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4095",
        4096,
        1_000_000,
    ) else e {
        Assert(match e {
            ScramFailed { true }
            _ { false }
        })
        min_rej = true
        ""
    }
    Assert(min_rej)

    // RFC 5802 strict r=, s=, i= order MUST reject reordered attributes.
    var order_rej := false
    _ = ScramProcessServerFirst(
        a,
        mut st3,
        "pencil",
        "s=W22ZaJ0SNY7soEsUEjb6gQ==,r=clientNonceExtra,i=4096",
        4096,
        1_000_000,
    ) else e {
        Assert(match e {
            ScramFailed { true }
            _ { false }
        })
        order_rej = true
        ""
    }
    Assert(order_rej)

    // Embedded NUL in ScramBeginWithNonce username MUST be rejected.
    var nul_user_rej := false
    _ = ScramBeginWithNonce(a, "alice\0admin", "validNonce") else e {
        Assert(match e {
            ScramFailed { true }
            _ { false }
        })
        nul_user_rej = true
        (state: st3, client_first: "")
    }
    Assert(nul_user_rej)

    // ScramState.Wipe zeroes expected_server_sig and clears has_expected_sig.
    (state: s4, ..) := ScramBeginWithNonce(a, "user", "rOprNGfwEbeRWgbNEkqO").Must()
    var st4 := s4
    _ = ScramProcessServerFirst(a, mut st4, "pencil", server_first, 4096, 1_000_000).Must()
    Assert(st4.has_expected_sig)
    st4.Wipe()
    Assert(!st4.has_expected_sig)
    var sig_or: u8 = 0
    for b in st4.expected_server_sig {
        sig_or |= b
    }
    Assert(sig_or == 0)

    // Username escaping '=' -> '=3D' and ',' -> '=2C'.
    Assert(ScramEscapeUser(a, "a=b,c").Must() == "a=3Db=2Cc")

    // SASLprep: NBSP -> space, soft-hyphen stripped, NFKC applied, C.2/C.7/C.8 rejected.
    Assert(SaslPrep(a, "plain-ascii-123!").Must() == "plain-ascii-123!")
    Assert(SaslPrep(a, "a\u{00A0}b\u{00AD}c").Must() == "a bc")
    // Fullwidth 'Ａ' (U+FF21) normalizes to 'A' under NFKC.
    Assert(SaslPrep(a, "\u{FF21}bc").Must() == "Abc")
    for bad_pw in ["bad\u{0007}bell", "bad\u{2FF0}c7", "bad\u{200E}c8", "bad\u{202E}bidi"] {
        var pw_rej := false
        _ = SaslPrep(a, bad_pw) else e {
            Assert(match e {
                ScramFailed { true }
                _ { false }
            })
            pw_rej = true
            ""
        }
        Assert(pw_rej)
    }
}

test "PG-Codec binary numeric base-10000 exact decimal formatting" (sys: &System) {
    a := sys.arena

    // 123.4500: ndigits=2, weight=0, sign=0, dscale=4, digits=[123, 4500]
    var n1: [12]u8 = [0; 12]
    PutBe16(mut n1[..], 0, 2)
    PutBe16(mut n1[..], 2, 0)
    PutBe16(mut n1[..], 4, 0)
    PutBe16(mut n1[..], 6, 4)
    PutBe16(mut n1[..], 8, 123)
    PutBe16(mut n1[..], 10, 4500)
    Assert(DecodeNumericBinary(a, &n1).Must() == "123.4500")

    // -0.005: ndigits=1, weight=-1, sign=0x4000, dscale=3, digits=[50]
    var n2: [10]u8 = [0; 10]
    PutBe16(mut n2[..], 0, 1)
    PutBe16(mut n2[..], 2, 0xFFFF) // -1
    PutBe16(mut n2[..], 4, 0x4000)
    PutBe16(mut n2[..], 6, 3)
    PutBe16(mut n2[..], 8, 50)
    Assert(DecodeNumericBinary(a, &n2).Must() == "-0.005")

    // 0.00005: ndigits=1, weight=-2, sign=0, dscale=5, digits=[5000]
    var n3: [10]u8 = [0; 10]
    PutBe16(mut n3[..], 0, 1)
    PutBe16(mut n3[..], 2, 0xFFFE) // -2
    PutBe16(mut n3[..], 4, 0)
    PutBe16(mut n3[..], 6, 5)
    PutBe16(mut n3[..], 8, 5000)
    Assert(DecodeNumericBinary(a, &n3).Must() == "0.00005")

    // 1000000: ndigits=1, weight=1, sign=0, dscale=0, digits=[100]
    var n4: [10]u8 = [0; 10]
    PutBe16(mut n4[..], 0, 1)
    PutBe16(mut n4[..], 2, 1)
    PutBe16(mut n4[..], 4, 0)
    PutBe16(mut n4[..], 6, 0)
    PutBe16(mut n4[..], 8, 100)
    Assert(DecodeNumericBinary(a, &n4).Must() == "1000000")

    // Zero: ndigits=0, weight=0, sign=0, dscale=2 -> "0.00"
    var n5: [8]u8 = [0; 8]
    PutBe16(mut n5[..], 6, 2)
    Assert(DecodeNumericBinary(a, &n5).Must() == "0.00")

    // NaN, Infinity, -Infinity
    var n_nan: [8]u8 = [0; 8]
    PutBe16(mut n_nan[..], 4, 0xC000)
    Assert(DecodeNumericBinary(a, &n_nan).Must() == "NaN")
    PutBe16(mut n_nan[..], 4, 0xD000)
    Assert(DecodeNumericBinary(a, &n_nan).Must() == "Infinity")
    PutBe16(mut n_nan[..], 4, 0xF000)
    Assert(DecodeNumericBinary(a, &n_nan).Must() == "-Infinity")
}

ExpectInvalidUuid(s: str) {
    _ = ParseUuid(s) else e {
        match e {
            Protocol(..) { return }
            _ { Panic("expected Protocol") }
        }
    }
    Panic("accepted a malformed UUID")
}

test "PG-Codec UUID rejects separators in place of both digits" {
    ExpectInvalidUuid("550e8400-e29b-41d4-a716-4466554400--")
    ExpectInvalidUuid("{550e8400-e29b-41d4-a716-4466554400--}")
}

test "PG-Codec UUID checks every digit and separator in all four layouts" (sys: &System) {
    canonical := "550e8400-e29b-41d4-a716-446655440001"
    for s in [
        canonical,
        "{550E8400-e29b-41d4-a716-446655440001}",
        "550e8400e29b41d4a716446655440001",
        "{550E8400E29B41D4A716446655440001}",
    ] {
        Assert(FormatUuid(sys.arena, ParseUuid(s).Must()).Must() == canonical)
        var buf: [38]u8 = Zero()
        (mut buf[..s.Len()]).CopyFrom(s.AsBytes())
        for i in 0..s.Len() {
            saved := buf[i]
            buf[i] = if saved == b'-' { b'0' } else { b'-' }
            ExpectInvalidUuid(str.From(buf[..s.Len()]).Must())
            buf[i] = saved
        }
    }
}

test "PG-Codec UUID text field reports TypeMismatch for a missing digit" (sys: &System) {
    bad := b"550e8400-e29b-41d4-a716-4466554400-0"
    row := MakeTestRow(sys.arena, "id", OidUuid, 0, some(bad))
    _ = row.Uuid(0) else e {
        Assert(match e {
            TypeMismatch(col, oid, want) { col == 0 && oid == OidUuid && want == "uuid" }
            _ { false }
        })
        return
    }
    Panic("accepted a malformed UUID field")
}

test "PG-Codec UUID protocol details and network-order parameter and row" (sys: &System) {
    for (s, detail) in [
        (s: "x", detail: "invalid UUID length"),
        (s: "z0112233_4455-6677-8899-aabbccddeeff", detail: "invalid UUID hyphen layout"),
        (s: "00112233-4455-6677-8899-aabbccddeefg", detail: "invalid hex digit in UUID"),
        (s: "{00112233445566778899aabbccddeefg}", detail: "invalid hex digit in UUID"),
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
    canonical := "00112233-4455-6677-8899-aabbccddeeff"
    id := uuid.Parse(canonical).Must()
    param := Param.Uuid(v: id.Bytes())
    a := sys.heap.Alloc()
    var buf := HeapList[u8].New(a)
    defer buf.Free(a)
    try EncodeParam(mut buf, a, &param)
    wire := b"\x00\x00\x00\x10\x00\x11\x22\x33\x44\x55\x66\x77\x88\x99\xaa\xbb\xcc\xdd\xee\xff"
    Assert(buf.Len() == wire.Len())
    for i in 0..wire.Len() {
        Assert(buf.Items()[i] == wire[i])
    }
    row := MakeTestRow(sys.arena, "id", OidUuid, 1, some(wire[4..]))
    Assert(uuid.FromBytes(row.Uuid(0).Must()).Eq(&id))
    Assert(row.UuidStr(sys.arena, 0).Must() == canonical)
    nil_bytes: [16]u8 = Zero()
    present := MakeTestRow(sys.arena, "id", OidUuid, 1, some(&nil_bytes))
    absent := MakeTestRow(sys.arena, "id", OidUuid, 1, none)
    Assert(uuid.FromBytes(present.UuidOpt(0).Must().Must()).IsNil())
    Assert(absent.UuidOpt(0).Must().IsNone() && absent.UuidStrOpt(sys.arena, 0).Must().IsNone())
    for col in [-1, present.Len()] {
        Assert(present.IsNull(col))
        Assert(present.UuidOpt(col).Must().IsNone())
        Assert(present.UuidStrOpt(sys.arena, col).Must().IsNone())
        _ = present.Uuid(col) else e {
            Assert(match e {
                TypeMismatch(col: n, ..) { n == col }
                _ { false }
            })
            continue
        }
        Panic("required UUID accepted an absent column")
    }
}

test "PG-Codec UUID arena refusal preserves earlier output and permits retry" (sys: &System) {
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

test "PG-Codec UUID, Date, Timestamp, Time, JSONB, Bytea, Arrays, and Row getters" (sys: &System) {
    a := sys.arena

    // UUID parse & format round-trip
    u_str := "550e8400-e29b-41d4-a716-446655440000"
    u_bytes := ParseUuid(u_str).Must()
    Assert(u_bytes[0] == 0x55 && u_bytes[15] == 0x00)
    Assert(FormatUuid(a, u_bytes).Must() == u_str)
    u_compact := ParseUuid("550E8400E29B41D4A716446655440000").Must()
    Assert(FormatUuid(a, u_compact).Must() == u_str)
    u_braced := ParseUuid("{550e8400-e29b-41d4-a716-446655440000}").Must()
    Assert(FormatUuid(a, u_braced).Must() == u_str)

    // PG epoch <-> std.time.Time (including pre-2000 negative timestamps!)
    t_pg_epoch := PgUsToTime(0)
    Assert(t_pg_epoch.Unix() == PgEpochUnixSecs)
    Assert(TimeToPgUs(t_pg_epoch) == 0)
    t_unix_epoch := time.FromUnix(0, 0)
    us_unix := TimeToPgUs(t_unix_epoch)
    Assert(us_unix == -PgEpochUnixSecs * 1_000_000)
    Assert(PgUsToTime(us_unix).Unix() == 0)
    // Negative fractional microsecond floor rounding: -1 us -> 1999-12-31T23:59:59.999999Z
    t_neg1 := PgUsToTime(-1)
    Assert(t_neg1.Unix() == PgEpochUnixSecs - 1)
    Assert(TimeToPgUs(t_neg1) == -1)

    // Date text parsing
    Assert(ParseDateText("2000-01-01").Must() == 0)
    Assert(ParseDateText("1970-01-01").Must() == -10_957)
    Assert(ParseDateText("2024-02-29").Must() == 8825)

    // Timestamp text parsing with micros and timezone offset
    Assert(ParseTimestampText("2000-01-01 00:00:00").Must() == 0)
    Assert(ParseTimestampText("2000-01-01 00:00:01.25+00").Must() == 1_250_000)
    Assert(ParseTimestampText("2000-01-01 04:00:00+04:00").Must() == 0)

    // Binary JSONB version byte stripping
    var jb: [10]u8 = [1, b'{', b'"', b'k', b'"', b':', b'4', b'2', b'}', b' ']
    r_jb := MakeTestRow(a, "doc", OidJsonb, 1, some(jb[0..9]))
    Assert(r_jb.Str(0).Must() == "{\"k\":42}")

    // Bytea text hex decoding `\xdeadbeef`
    r_ba := MakeTestRow(a, "raw", OidBytea, 0, some(b"\\xdeadbeef"))
    ba := r_ba.Bytes(a, 0).Must()
    Assert(ba.Len() == 4 && ba[0] == 0xDE && ba[1] == 0xAD && ba[2] == 0xBE && ba[3] == 0xEF)

    // Binary & text array codecs
    var buf := HeapList[u8].New(sys.heap.Alloc())
    defer buf.Free(sys.heap.Alloc())
    var ints: [3]i32 = [10, -20, 30]
    p_arr := Param.I32Array(v: &ints)
    EncodeParam(mut buf, sys.heap.Alloc(), &p_arr).Must()
    // Skip 4-byte EncodeParam length prefix
    r_i32a := MakeTestRow(a, "nums", OidInt4Array, 1, some(buf.Items()[4..]))
    got_i32 := r_i32a.I32Array(a, 0).Must()
    Assert(got_i32.Len() == 3 && got_i32[0] == 10 && got_i32[1] == -20 && got_i32[2] == 30)

    // Text array with quotes, commas, escaped quotes
    r_stra := MakeTestRow(
        a,
        "tags",
        OidTextArray,
        0,
        some(b"{alpha,\"beta,gamma\",\"quote\\\"here\"}"),
    )
    got_str := r_stra.StrArray(a, 0).Must()
    Assert(got_str.Len() == 3)
    Assert(got_str[0] == "alpha")
    Assert(got_str[1] == "beta,gamma")
    Assert(got_str[2] == "quote\"here")

    // NULL handling & Opt getters
    r_null := MakeTestRow(a, "opt", OidInt4, 1, none)
    Assert(r_null.IsNull(0))
    Assert(r_null.I32Opt(0).Must().IsNone())
    Assert(r_null.ColIndex("opt").Must() == 0)
    Assert(r_null.ColIndex("missing").IsNone())
    _ = r_null.I32(0) else e {
        Assert(match e {
            TypeMismatch(col, oid, want) { col == 0 && oid == OidInt4 && want == "i32" }
            _ { false }
        })
        0
    }
}

test "PG-Url ParseUrl covers postgres/postgresql, percent-decoding, IPv6, Unix socket, and query params" (sys: &System) {
    a := sys.arena

    c1 := ParseUrl(
        a,
        "postgres://alice%40corp:s%3Ae%40cret@db.example.com:5433/appdb?sslmode=verify-full&application_name=mk_test&connect_timeout=7",
    ).Must()
    Assert(c1.user == "alice@corp")
    Assert(c1.password == "s:e@cret")
    Assert(c1.host == "db.example.com")
    Assert(c1.port == 5433)
    Assert(c1.database == "appdb")
    Assert(c1.ssl_mode == SslMode.VerifyFull)
    Assert(c1.app_name.Must() == "mk_test")
    Assert(c1.connect_timeout.Nanos() == time.Seconds(7).Nanos())

    // IPv6 host + postgresql:// + duration timeout
    c2 := ParseUrl(
        a,
        "POSTGRESQL://pguser@[::1]:5434/prod?sslmode=require&connect_timeout=2500ms",
    ).Must()
    Assert(c2.host == "::1")
    Assert(c2.port == 5434)
    Assert(c2.user == "pguser")
    Assert(c2.database == "prod")
    Assert(c2.ssl_mode == SslMode.Require)
    Assert(c2.connect_timeout.Nanos() == time.Millis(2500).Nanos())

    // Unix socket host query param
    c3 := ParseUrl(a, "postgres:///localdb?host=/var/run/postgresql&sslmode=disable").Must()
    Assert(c3.host == "/var/run/postgresql")
    Assert(c3.database == "localdb")
    Assert(c3.ssl_mode == SslMode.Disable)

    // Partial zero Config compatibility
    cz := Config(host: "127.0.0.1", user: "postgres", password: "pw", database: "db", ..zero)
    Assert(cz.ssl_mode == SslMode.Prefer)
    Assert(cz.port == 0)
    Assert(EffectivePort(cz.port) == 5432)
    Assert(cz.app_name.IsNone())
    Assert(cz.ca_pem.IsNone())

    // Invalid URLs fail with InvalidUrl
    for bad in [
        "http://localhost/db",
        "postgres://host:99999/db",
        "postgres://host/db?sslmode=bogus",
        "postgres://[::1/db",
        "postgres://host/db?connect_timeout=-5",
    ] {
        _ = ParseUrl(a, bad) else e {
            Assert(match e {
                InvalidUrl(..) { true }
                _ { false }
            })
            DefaultConfig()
        }
    }
}

test "PG-Errors ServerError parsing, Format, and SQLSTATE classifiers" (sys: &System) {
    a := sys.arena
    // Build a realistic ErrorResponse ('E') body for unique_violation 23505
    var b := List[u8].New(a)
    for pair in [
        (k: b'V', v: "ERROR"),
        (k: b'C', v: "23505"),
        (k: b'M', v: "duplicate key value violates unique constraint \"users_email_key\""),
        (k: b'D', v: "Key (email)=(a@b.com) already exists."),
        (k: b'H', v: "Use ON CONFLICT DO NOTHING."),
        (k: b'n', v: "users_email_key"),
        (k: b's', v: "public"),
        (k: b't', v: "users"),
        (k: b'c', v: "email"),
    ] {
        b.Push(pair.k).Must()
        b.Extend(pair.v.AsBytes()).Must()
        b.Push(0).Must()
    }
    b.Push(0).Must()

    se := ParseServerError(b.Done()[..])
    Assert(se.Severity() == "ERROR")
    Assert(se.Code() == "23505")
    Assert(se.Constraint() == "users_email_key")
    Assert(se.Schema() == "public")
    Assert(se.Table() == "users")
    Assert(se.Column() == "email")
    Assert(se.Hint() == "Use ON CONFLICT DO NOTHING.")

    err: Error = se
    Assert(SqlState(&err).Must() == "23505")
    Assert(IsUniqueViolation(err))
    Assert(!IsForeignKeyViolation(err))
    Assert(!IsSerializationFailure(err))
    Assert(!IsDeadlock(err))
    Assert(!IsTransient(err))

    // Verify 40001 / 40P01 / 23503 classification
    e_ser: Error = ServerError(
        severity: ErrTag.From("ERROR"),
        code: SqlCode.From("40001"),
        message: ErrMsg.From("could not serialize access"),
        ..zero
    )
    Assert(IsSerializationFailure(e_ser))
    Assert(IsTransient(e_ser))

    e_dl: Error = ServerError(
        severity: ErrTag.From("ERROR"),
        code: SqlCode.From("40P01"),
        message: ErrMsg.From("deadlock detected"),
        ..zero
    )
    Assert(IsDeadlock(e_dl))
    Assert(IsTransient(e_dl))

    e_fk: Error = ServerError(
        severity: ErrTag.From("ERROR"),
        code: SqlCode.From("23503"),
        message: ErrMsg.From("violates foreign key constraint"),
        ..zero
    )
    Assert(IsForeignKeyViolation(e_fk))
    Assert(!IsTransient(e_fk))
}

test "PG-StmtCache bounded LRU hit, eviction, and pending Close queueing" (sys: &System) {
    alloc := sys.heap.Alloc()
    var cache := StmtCache.New(alloc, 2)
    defer cache.Free(alloc)

    var oids: [1]u32 = [OidInt4]
    Assert(cache.Lookup("SELECT $1", &oids).IsNone())
    i1 := cache.Insert(alloc, "SELECT $1", &oids).Must()
    Assert(i1 == 0)
    i2 := cache.Insert(alloc, "SELECT $1 + 1", &oids).Must()
    Assert(i2 == 1)
    // Touch first entry so second becomes LRU
    Assert(cache.Lookup("SELECT $1", &oids).IsSome())
    // Insert third -> evicts "SELECT $1 + 1" (`_mk_2`)
    _ = cache.Insert(alloc, "SELECT $1 + 2", &oids).Must()
    Assert(cache.Len() == 2)
    Assert(cache.evictions == 1)
    Assert(cache.pending_closes.Len() == 1)
    Assert(cache.pending_closes.Items()[0].Str() == "_mk_2")
    Assert(cache.Lookup("SELECT $1 + 1", &oids).IsNone())
    Assert(cache.Lookup("SELECT $1", &oids).IsSome())
}

test "PG-Security NUL smuggling, binary array DoS, date/array/oid hardening, wire limits, and query +" (sys: &System) {
    a := sys.arena
    alloc := sys.heap.Alloc()

    // 1. NUL byte rejection in ParseUrl (userinfo, host, db, query key & value) and '+' preservation.
    c_plus := ParseUrl(
        a,
        "postgres://host/db?password=a+b%2Bc&application_name=foo+bar",
    ).Must()
    Assert(c_plus.password == "a+b+c")
    Assert(c_plus.app_name.Must() == "foo+bar")

    for bad_url in [
        "postgres://alice%00admin:pw@localhost/db",
        "postgres://alice:pw%00x@localhost/db",
        "postgres://local%00host/db",
        "postgres://localhost/db%00evil",
        "postgres://localhost/db?application_name=ok%00options=-c",
        "postgres://localhost/db?bad%00key=val",
        "postgres://localhost/db?password=p\0w",
    ] {
        var got_inv := false
        _ = ParseUrl(a, bad_url) else e {
            got_inv = match e {
                InvalidUrl(..) { true }
                _ { false }
            }
            DefaultConfig()
        }
        Assert(got_inv)
    }

    // 2. PushCStr rejects embedded NUL with Protocol; EndMsg enforces max_message_bytes; ShrinkIfOversized works.
    var w := Wire.New(alloc, 64).Must()
    defer w.Free(alloc)
    var nul_proto := false
    w.WriteStartup(alloc, "alice\0admin", "db", none) else e {
        nul_proto = match e {
            Protocol(..) { true }
            _ { false }
        }
    }
    Assert(nul_proto)
    w.ClearTx()

    var over_msg: [80]u8 = [b'A'; 80]
    var over_proto := false
    w.WriteQuery(alloc, str.From(&over_msg).Must()) else e {
        over_proto = match e {
            Protocol(..) { true }
            _ { false }
        }
    }
    Assert(over_proto)
    w.ClearTx()

    // Oversized rx/tx buffers (> 256 KiB) shrink back to defaults.
    w.rx_buf.Resize(alloc, 300_000, 0).Must()
    w.tx_buf.Reserve(alloc, 300_000).Must()
    Assert(w.rx_buf.Cap() > WireShrinkThreshold && w.tx_buf.Cap() > WireShrinkThreshold)
    w.ShrinkIfOversized(alloc)
    Assert(w.rx_buf.Cap() == WireDefaultBufCap && w.tx_buf.Cap() <= WireDefaultTxCap * 2)

    // 3. Binary array pre-allocation amplification DoS: dim_len = 0x7FFF_FFFF on a 20-byte frame.
    var dos_arr: [20]u8 = [0; 20]
    PutBe32(mut dos_arr[..], 0, 1)            // ndim = 1
    PutBe32(mut dos_arr[..], 4, 0)            // hasnull = 0
    PutBe32(mut dos_arr[..], 8, OidInt4)      // elem_oid = int4
    PutBe32(mut dos_arr[..], 12, 0x7FFF_FFFF) // dim_len = 2^31 - 1
    PutBe32(mut dos_arr[..], 16, 1)           // lower bound = 1

    r_dos32 := MakeTestRow(a, "a4", OidInt4Array, 1, some(&dos_arr))
    var dos32_rej := false
    _ = r_dos32.I32Array(a, 0) else e {
        dos32_rej = match e {
            TypeMismatch(..) { true }
            _ { false }
        }
        List[i32].New(a).Done()[..]
    }
    Assert(dos32_rej)

    PutBe32(mut dos_arr[..], 8, OidInt8)
    r_dos64 := MakeTestRow(a, "a8", OidInt8Array, 1, some(&dos_arr))
    var dos64_rej := false
    _ = r_dos64.I64Array(a, 0) else e {
        dos64_rej = match e {
            TypeMismatch(..) { true }
            _ { false }
        }
        List[i64].New(a).Done()[..]
    }
    Assert(dos64_rej)

    PutBe32(mut dos_arr[..], 8, OidText)
    r_doss := MakeTestRow(a, "as", OidTextArray, 1, some(&dos_arr))
    var doss_rej := false
    _ = r_doss.StrArray(a, 0) else e {
        doss_rej = match e {
            TypeMismatch(..) { true }
            _ { false }
        }
        List[str].New(a).Done()[..]
    }
    Assert(doss_rej)

    // 4. Date/Timestamp exact consumption (reject BC / trailing) and binary infinity in Row.Time.
    Assert(ParseDateText("0044-03-15 BC").IsNone())
    Assert(ParseDateText("2024-01-01 extra").IsNone())
    Assert(ParseTimestampText("0044-03-15 00:00:00 BC").IsNone())
    Assert(ParseTimestampText("2024-01-01 00:00:00+00 BC").IsNone())
    Assert(ParseTimestampText("2024-01-01 00:00:00.").IsNone())

    for inf_v in [PgTimestampMinInf, PgTimestampMaxInf] {
        var tb: [8]u8 = [0; 8]
        PutBe64(mut tb[..], 0, Trunc[u64](inf_v))
        r_inf := MakeTestRow(a, "ts", OidTimestamptz, 1, some(&tb))
        var inf_rej := false
        _ = r_inf.Time(0) else e {
            inf_rej = match e {
                TypeMismatch(..) { true }
                _ { false }
            }
            time.FromUnix(0, 0)
        }
        Assert(inf_rej)
    }

    // 5. ParseTextArrayItems rejects nested braces, trailing commas, and empty unquoted elements.
    for bad_arr in ["{{1,2},{3,4}}", "{a,}", "{\"a\",}", "{,a}", "{a,,b}", "{a}b}", "{a{b}"] {
        Assert(ParseTextArrayItems(a, bad_arr).Must().IsNone())
    }
    // Quoted empty string and quoted braces remain valid.
    good_q := ParseTextArrayItems(a, "{\"\",\"{ok}\"}").Must().Must()
    Assert(good_q.Len() == 2 && good_q.Items()[0] == "" && good_q.Items()[1] == "{ok}")

    // 6. Row.I32 rejects binary OidOid >= 2^31 with TypeMismatch; Row.I64 accepts it unsigned.
    var big_oid: [4]u8 = [0; 4]
    PutBe32(mut big_oid[..], 0, 3_000_000_000)
    r_oid := MakeTestRow(a, "oid", OidOid, 1, some(&big_oid))
    Assert(r_oid.I64(0).Must() == 3_000_000_000)
    var oid_rej := false
    _ = r_oid.I32(0) else e {
        oid_rej = match e {
            TypeMismatch(..) { true }
            _ { false }
        }
        0
    }
    Assert(oid_rej)

    // 7. NoParams exported constant sanity check.
    Assert(NoParams.Len() == 0)
}
