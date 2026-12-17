// Why: the RESP2/RESP3 codec, URL parser, DoS limit checks, and error
// classifier are pure wire-level boundaries exposed to untrusted input and must
// be verified across every wire type, edge value, chunk split, and failure mode.
//
// What: unit tests covering all RESP2 & RESP3 wire prefixes, inf/-inf/nan,
// binary \r\n\0 safety, inline '|' attributes, 1-byte chunked streaming over
// RespReader, Limits enforcement, ParseUrl, and typed error classification.
//
// How: uses DecodeResp for in-memory frames and a custom 1-byte-at-a-time
// net.Transport boxed with net.NewConn to exercise the real streaming
// RespReader path with zero unsafe code.

import std.mem
import std.net
import std.time

// OneByteTransport yields at most 1 byte per Read call from a fixed slice to
// stress-test RespReader's chunk-boundary, CRLF-split, and compaction logic.
struct OneByteTransport {
    state: Mutex[(data: []u8, pos: int)]
}

impl net.Transport for OneByteTransport {
    Read(&self, io: Io, buf: mut []u8): net.Error!int {
        if buf.Len() == 0 {
            return 0
        }
        var g := try self.state.Lock(io)
        defer g.Unlock()
        st := g.Mut()
        if st.pos >= st.data.Len() {
            return 0
        }
        buf[0] = st.data[st.pos]
        st.pos += 1
        return 1
    }

    WriteAll(&self, io: Io, data: []u8): net.Error!void {
    }

    Shutdown(&self, io: Io, how: net.Shutdown): net.Error!void {
    }

    PeerAddr(&self): ?net.Addr {
        return none
    }

    Close(&self, io: Io): net.Error!void {
    }

    Abandon(self) {
    }
}

test "RESP2 and RESP3 every wire type and extractor" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    lim := DefaultLimits()

    // + Simple String
    r1 := try DecodeResp(&a, b"+OK\r\n", lim)
    Assert(r1.consumed == 5)
    Assert(r1.value.IsOk())
    Assert(try r1.value.AsStr() == "OK")

    // - Simple Error
    r2 := try DecodeResp(&a, b"-WRONGTYPE Operation against wrong key\r\n", lim)
    match r2.value {
        .ServerErr(kind, message) {
            Assert(kind == "WRONGTYPE")
            Assert(message == "Operation against wrong key")
        }
        _ { Assert(false) }
    }
    r2.value.Check() else e {
        Assert(IsWrongType(e))
        Assert(ErrorKind(e).Must() == "WRONGTYPE")
    }

    // : Integer (positive, negative, min/max)
    r3 := try DecodeResp(&a, b":-42\r\n", lim)
    Assert(try r3.value.AsInt() == -42)
    r3b := try DecodeResp(&a, b":9223372036854775807\r\n", lim)
    Assert(try r3b.value.AsInt() == 9_223_372_036_854_775_807)

    // $ Bulk String (normal, empty, null)
    r4 := try DecodeResp(&a, b"$5\r\nhello\r\n", lim)
    Assert(try r4.value.AsStr() == "hello")
    r4e := try DecodeResp(&a, b"$0\r\n\r\n", lim)
    Assert((try r4e.value.AsBytes()).Len() == 0)
    r4n := try DecodeResp(&a, b"$-1\r\n", lim)
    Assert(r4n.value.IsNull())

    // * Array (normal, empty, null)
    r5 := try DecodeResp(&a, b"*2\r\n:10\r\n$3\r\nfoo\r\n", lim)
    arr := try r5.value.AsArray()
    Assert(arr.Len() == 2)
    Assert(try arr[0].AsInt() == 10)
    Assert(try arr[1].AsStr() == "foo")
    r5n := try DecodeResp(&a, b"*-1\r\n", lim)
    Assert(r5n.value.IsNull())

    // _ RESP3 Null
    r6 := try DecodeResp(&a, b"_\r\n", lim)
    Assert(r6.value.IsNull())

    // # RESP3 Bool
    r7t := try DecodeResp(&a, b"#t\r\n", lim)
    Assert(try r7t.value.AsBool())
    r7f := try DecodeResp(&a, b"#f\r\n", lim)
    Assert(!(try r7f.value.AsBool()))

    // , RESP3 Double including inf, -inf, nan
    r8 := try DecodeResp(&a, b",3.14159\r\n", lim)
    f8 := try r8.value.AsF64()
    Assert(f8 > 3.1415 && f8 < 3.1416)
    r8inf := try DecodeResp(&a, b",inf\r\n", lim)
    Assert((try r8inf.value.AsF64()).Bits() == 0x7FF0_0000_0000_0000)
    r8ninf := try DecodeResp(&a, b",-inf\r\n", lim)
    Assert((try r8ninf.value.AsF64()).Bits() == 0xFFF0_0000_0000_0000)
    r8nan := try DecodeResp(&a, b",nan\r\n", lim)
    nan_bits := (try r8nan.value.AsF64()).Bits() & 0x7FFF_FFFF_FFFF_FFFF
    Assert(nan_bits > 0x7FF0_0000_0000_0000)

    // ( RESP3 BigNum
    r9 := try DecodeResp(&a, b"(3492890328409238509324850943850943825024385\r\n", lim)
    Assert(try r9.value.AsStr() == "3492890328409238509324850943850943825024385")

    // ! RESP3 Blob Error
    r10 := try DecodeResp(&a, b"!21\r\nSYNTAX invalid syntax\r\n", lim)
    match r10.value {
        .ServerErr(kind, message) {
            Assert(kind == "SYNTAX")
            Assert(message == "invalid syntax")
        }
        _ { Assert(false) }
    }

    // = RESP3 Verbatim String
    r11 := try DecodeResp(&a, b"=15\r\ntxt:Some string\r\n", lim)
    match r11.value {
        .Verbatim(fmt, data) {
            Assert(fmt[0] == b't' && fmt[1] == b'x' && fmt[2] == b't')
            Assert(str.From(data).Must() == "Some string")
        }
        _ { Assert(false) }
    }
    Assert(try r11.value.AsStr() == "Some string")

    // % RESP3 Map
    r12 := try DecodeResp(&a, b"%2\r\n+first\r\n:1\r\n+second\r\n:2\r\n", lim)
    entries := try r12.value.AsMap()
    Assert(entries.Len() == 2)
    Assert(try entries[0].key.AsStr() == "first" && try entries[0].value.AsInt() == 1)
    Assert(try entries[1].key.AsStr() == "second" && try entries[1].value.AsInt() == 2)

    // ~ RESP3 Set
    r13 := try DecodeResp(&a, b"~2\r\n+orange\r\n+apple\r\n", lim)
    set_items := try r13.value.AsArray()
    Assert(set_items.Len() == 2)
    Assert(try set_items[0].AsStr() == "orange" && try set_items[1].AsStr() == "apple")

    // > RESP3 Push
    r14 := try DecodeResp(&a, b">3\r\n$7\r\nmessage\r\n$4\r\nnews\r\n$2\r\nhi\r\n", lim)
    push_items := try r14.value.AsArray()
    Assert(push_items.Len() == 3)
    Assert(try push_items[0].AsStr() == "message" && try push_items[2].AsStr() == "hi")
}

test "RESP binary safety with NUL and CRLF and zero-interpolation encoder" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    alloc := sys.heap.Alloc()
    var tx := HeapList[u8].New(alloc)
    defer tx.Free(alloc)

    raw_bytes: [8]u8 = [0x00, b'\r', b'\n', 0xFF, 0x00, b'$', b'*', 0x7F]
    args: [5]Arg = [
        Arg.Str(s: "SET"),
        Arg.Str(s: "bin\r\nkey"),
        Arg.Bytes(b: &raw_bytes),
        Arg.I64(n: -9876543210),
        Arg.F64(f: 1.25),
    ]
    try EncodeCommand(alloc, mut tx, &args)

    // Decode the encoded request back with DecodeResp to verify lossless round-trip!
    decoded := try DecodeResp(&a, tx.Items(), DefaultLimits())
    Assert(decoded.consumed == tx.Len())
    items := try decoded.value.AsArray()
    Assert(items.Len() == 5)
    Assert(try items[0].AsStr() == "SET")
    Assert(try items[1].AsStr() == "bin\r\nkey")
    got_bin := try items[2].AsBytes()
    Assert(got_bin.Len() == 8)
    for i in 0..8 {
        Assert(got_bin[i] == raw_bytes[i])
    }
    Assert(try items[3].AsInt() == -9876543210)
    f := try items[4].AsF64()
    Assert(f == 1.25)

    // Verify special float encoding (inf, -inf, nan)
    tx.Clear()
    fargs: [3]Arg = [
        Arg.F64(f: f64.FromBits(0x7FF0_0000_0000_0000)),
        Arg.F64(f: f64.FromBits(0xFFF0_0000_0000_0000)),
        Arg.F64(f: f64.FromBits(0x7FF8_0000_0000_0000)),
    ]
    try EncodeCommand(alloc, mut tx, &fargs)
    fdec := try DecodeResp(&a, tx.Items(), DefaultLimits())
    fitems := try fdec.value.AsArray()
    Assert(try fitems[0].AsStr() == "inf")
    Assert(try fitems[1].AsStr() == "-inf")
    Assert(try fitems[2].AsStr() == "nan")
}

test "RESP3 inline attributes transparently stripped at top-level and nested" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    wire := b"|1\r\n+key-popularity\r\n%2\r\n$1\r\na\r\n,0.1923\r\n$1\r\nb\r\n,0.0012\r\n*2\r\n:2039123\r\n|1\r\n+ttl\r\n:30\r\n:9543892\r\n"
    res := try DecodeResp(&a, wire, DefaultLimits())
    Assert(res.consumed == wire.Len())
    arr := try res.value.AsArray()
    Assert(arr.Len() == 2)
    Assert(try arr[0].AsInt() == 2039123)
    Assert(try arr[1].AsInt() == 9543892)
}

test "RespReader 1-byte chunked streaming across all frame kinds and attributes" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    alloc := sys.heap.Alloc()

    wire := b"|1\r\n+meta\r\n:1\r\n%2\r\n+bin\r\n$6\r\n\x00\r\n!\xFF?\r\n+list\r\n*3\r\n#t\r\n,-inf\r\n=8\r\nmkd:test\r\n+DONE\r\n"
    t := OneByteTransport(state: Mutex[(data: []u8, pos: int)].New((data: wire, pos: 0)))
    conn := try net.NewConn[OneByteTransport](sys.heap, t)
    defer conn.Abandon()
    tr := TransportRef.Plain(conn: &conn)

    var rx := try RespReader.New(alloc, DefaultLimits())
    defer rx.Free(alloc)

    v1 := try rx.ReadValue(alloc, &a, sys.io, tr)
    entries := try v1.AsMap()
    Assert(entries.Len() == 2)
    Assert(try entries[0].key.AsStr() == "bin")
    b := try entries[0].value.AsBytes()
    Assert(b.Len() == 6 && b[0] == 0 && b[1] == b'\r' && b[2] == b'\n' && b[4] == 0xFF)
    list := try entries[1].value.AsArray()
    Assert(list.Len() == 3)
    Assert(try list[0].AsBool())
    Assert((try list[1].AsF64()).Bits() == 0xFFF0_0000_0000_0000)
    Assert(try list[2].AsStr() == "test")

    v2 := try rx.ReadValue(alloc, &a, sys.io, tr)
    Assert(try v2.AsStr() == "DONE")
}

test "RESP Limits DoS protection rejects oversized and deeply nested frames" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    strict := Limits(
        max_bulk_bytes: 8,
        max_collection_len: 3,
        max_depth: 2,
        max_line_bytes: 12,
    )

    // Oversized line
    _ = DecodeResp(&a, b"+0123456789abcdef\r\n", strict) else e {
        match e {
            FrameTooLarge {}
            _ { Assert(false) }
        }
    }
    // Oversized bulk rejected BEFORE allocating
    _ = DecodeResp(&a, b"$999999999\r\n", strict) else e {
        match e {
            FrameTooLarge {}
            _ { Assert(false) }
        }
    }
    // Oversized array length
    _ = DecodeResp(&a, b"*4\r\n:1\r\n:2\r\n:3\r\n:4\r\n", strict) else e {
        match e {
            FrameTooLarge {}
            _ { Assert(false) }
        }
    }
    // Deep nesting exceeds max_depth = 2
    _ = DecodeResp(&a, b"*1\r\n*1\r\n*1\r\n:1\r\n", strict) else e {
        match e {
            NestingTooDeep {}
            _ { Assert(false) }
        }
    }
    // Bare LF without CR
    _ = DecodeResp(&a, b"+OK\n", strict) else e {
        match e {
            ProtocolError(..) {}
            _ { Assert(false) }
        }
    }
    // Unknown prefix
    _ = DecodeResp(&a, b"?bad\r\n", strict) else e {
        match e {
            ProtocolError(..) {}
            _ { Assert(false) }
        }
    }
    // Negative bulk length below -1
    _ = DecodeResp(&a, b"$-2\r\n", strict) else e {
        match e {
            ProtocolError(..) {}
            _ { Assert(false) }
        }
    }
}

test "ParseUrl handles redis, rediss, unix, credentials, IPv6, and query options" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()

    // Full redis:// URL with percent-encoded user/pass, db, and query params
    c1 := try ParseUrl(
        &a,
        "redis://alice%40ops:p%40ss%3A1%21@10.0.0.5:6380/3?protocol=3&client_name=api-node&connect_timeout=5s",
    )
    Assert(!c1.tls)
    Assert(c1.host == "10.0.0.5")
    Assert(c1.port == 6380)
    Assert(c1.username.Must() == "alice@ops")
    Assert(c1.password.Must() == "p@ss:1!")
    Assert(c1.db == 3)
    Assert(c1.protocol == Protocol.Resp3)
    Assert(c1.client_name.Must() == "api-node")
    Assert(c1.connect_timeout.Nanos() == time.Seconds(5).Nanos())

    // rediss:// with default port, password-only auth, IPv6 host, tls_skip_verify
    c2 := try ParseUrl(
        &a,
        "rediss://:secret@[::1]/7?protocol=2&tls_skip_verify=true&tls_server_name=redis.local",
    )
    Assert(c2.tls)
    Assert(c2.host == "[::1]")
    Assert(c2.port == 6379)
    Assert(c2.username.IsNone())
    Assert(c2.password.Must() == "secret")
    Assert(c2.db == 7)
    Assert(c2.protocol == Protocol.Resp2)
    Assert(c2.tls_skip_verify)
    Assert(c2.tls_server_name.Must() == "redis.local")

    // unix:// socket with credentials and db query param
    c3 := try ParseUrl(&a, "unix://default:pw@/var/run/redis.sock?db=2&protocol=auto")
    Assert(!c3.tls)
    Assert(c3.unix_path.Must() == "/var/run/redis.sock")
    Assert(c3.username.Must() == "default")
    Assert(c3.password.Must() == "pw")
    Assert(c3.db == 2)
    Assert(c3.protocol == Protocol.Auto)

    // Literal '+' preserved in credentials and query values (never converted to space)
    c4 := try ParseUrl(
        &a,
        "redis://u+1:p+2@127.0.0.1:6379/0?client_name=app+v1%20node&tls_server_name=s+1.local",
    )
    Assert(c4.username.Must() == "u+1")
    Assert(c4.password.Must() == "p+2")
    Assert(c4.client_name.Must() == "app+v1 node")
    Assert(c4.tls_server_name.Must() == "s+1.local")

    // Invalid URLs fail cleanly with InvalidUrl
    bad_urls: [5]str = [
        "",
        "http://127.0.0.1:6379",
        "redis://127.0.0.1/notadb",
        "redis://127.0.0.1:6379?protocol=9",
        "unix://",
    ]
    for u in bad_urls {
        _ = ParseUrl(&a, u) else e {
            match e {
                InvalidUrl(..) {}
                _ { Assert(false) }
            }
            continue
        }
        Assert(false)
    }
}

test "Error classification helpers and ErrorText UTF-8 safety" (sys: &System) {
    e_wt := ClassifyServerError(
        "WRONGTYPE",
        "Operation against a key holding the wrong kind of value",
    )
    Assert(IsWrongType(e_wt))
    Assert(!IsNoAuth(e_wt))
    Assert(!IsTransient(e_wt))
    Assert(ErrorKind(e_wt).Must() == "WRONGTYPE")
    Assert(ErrorMessage(&e_wt).Must().StartsWith("Operation"))

    e_noauth := ClassifyServerError("NOAUTH", "Authentication required.")
    Assert(IsNoAuth(e_noauth))
    Assert(ErrorKind(e_noauth).Must() == "NOAUTH")

    e_wrongpass := ClassifyServerError("WRONGPASS", "invalid username-password pair")
    Assert(IsNoAuth(e_wrongpass))
    Assert(ErrorKind(e_wrongpass).Must() == "WRONGPASS")

    e_busy := ClassifyServerError("BUSYGROUP", "Consumer Group name already exists")
    Assert(IsBusyGroup(e_busy))
    Assert(ErrorKind(e_busy).Must() == "BUSYGROUP")

    e_noscript := ClassifyServerError("NOSCRIPT", "No matching script")
    Assert(IsNoScript(e_noscript))
    Assert(ErrorKind(e_noscript).Must() == "NOSCRIPT")

    e_loading := ClassifyServerError("LOADING", "Redis is loading the dataset in memory")
    Assert(IsTransient(e_loading))
    Assert(ErrorKind(e_loading).Must() == "LOADING")

    e_custom := ClassifyServerError("CUSTOMMOD", "custom detail")
    Assert(ErrorKind(e_custom).Must() == "SERVER")
    Assert(ErrorMessage(&e_custom).Must() == "CUSTOMMOD custom detail")

    Assert(IsTransient(net.Reset))
    Assert(IsTransient(DirtyConn))
    Assert(IsTransient(PoolExhausted))
    Assert(IsTransient(Closed))

    // ErrorText truncates multi-byte UTF-8 safely without splitting scalars
    var long := Text.New(sys.arena)
    for _ in 0..100 {
        try long.Push("€") // 3 bytes each -> 300 bytes total > 256
    }
    et := ErrorText.From(long.Done())
    Assert(et.Len() <= MaxErrorTextBytes)
    Assert(et.Len() == 255) // 85 * 3 = 255 bytes
    Assert(et.Str().Len() == 255)
}

test "RESP pre-allocation amplification DoS capped on truncated *1048576 nested 32 deep" (sys: &System) {
    var build := try Arena.New(sys.heap)
    defer build.Free()

    // Build 32 nested truncated `*1048576\r\n` headers (only 320 bytes on wire).
    var bomb := List[u8].New(&build)
    for _ in 0..32 {
        for b in b"*1048576\r\n" {
            try bomb.Push(b)
        }
    }
    wire := bomb.Done()[..]
    lim := DefaultLimits()

    // 1. In-memory DecodeResp must fail cleanly with minimal peak memory (< 256 KiB vs >1 GiB uncapped).
    var c1 := mem.Counting.New(sys.heap.Alloc())
    {
        var a1 := try Arena.NewIn(c1.Alloc())
        defer a1.Free()
        var failed := false
        _ = DecodeResp(&a1, wire, lim) else e {
            failed = match e {
                ProtocolError(..) | NestingTooDeep { true }
                _ { false }
            }
        }
        Assert(failed)
    }
    Assert(c1.Peak() < 262_144)

    // 2. Streaming RespReader must also fail cleanly with minimal peak memory (< 1 MiB vs >1 GiB uncapped).
    var c2 := mem.Counting.New(sys.heap.Alloc())
    {
        var a2 := try Arena.NewIn(c2.Alloc())
        defer a2.Free()
        t := OneByteTransport(state: Mutex[(data: []u8, pos: int)].New((data: wire, pos: 0)))
        conn := try net.NewConn[OneByteTransport](sys.heap, t)
        defer conn.Abandon()
        var rx := try RespReader.New(sys.heap.Alloc(), lim)
        defer rx.Free(sys.heap.Alloc())
        var failed := false
        _ = rx.ReadValue(sys.heap.Alloc(), &a2, sys.io, TransportRef.Plain(conn: &conn)) else e {
            failed = match e {
                Closed | ProtocolError(..) | NestingTooDeep { true }
                _ { false }
            }
        }
        Assert(failed)
    }
    Assert(c2.Peak() < 1_048_576)

    // 3. Real arrays > 256 elements still grow dynamically and decode losslessly.
    var big := List[u8].New(&build)
    for b in b"*300\r\n" {
        try big.Push(b)
    }
    for _ in 0..300 {
        for b in b":7\r\n" {
            try big.Push(b)
        }
    }
    big_wire := big.Done()[..]
    dec := try DecodeResp(&build, big_wire, lim)
    arr := try dec.value.AsArray()
    Assert(arr.Len() == 300)
    Assert(try arr[0].AsInt() == 7 && try arr[299].AsInt() == 7)
}

test "ReadNonPushOverRef skips RESP3 attributed push frame before command reply" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    alloc := sys.heap.Alloc()

    // Attributed '>' push frame followed by an attributed '+PONG' command reply.
    wire := b"|1\r\n+k\r\n+v\r\n>2\r\n+msg\r\n+hi\r\n|1\r\n+meta\r\n:1\r\n+PONG\r\n"
    t := OneByteTransport(state: Mutex[(data: []u8, pos: int)].New((data: wire, pos: 0)))
    conn := try net.NewConn[OneByteTransport](sys.heap, t)
    defer conn.Abandon()
    tr := TransportRef.Plain(conn: &conn)

    var rx := try RespReader.New(alloc, DefaultLimits())
    defer rx.Free(alloc)

    reply := try ReadNonPushOverRef(alloc, &a, sys.io, tr, mut rx)
    Assert(try reply.AsStr() == "PONG")

    // Verify RespReader.ShrinkIfIdle reclaims an oversized (> 256 KiB) idle buffer back to DefaultRxCap.
    var big_line := List[u8].New(&a)
    try big_line.Push(b'+')
    for _ in 0..300_000 {
        try big_line.Push(b'x')
    }
    try big_line.Push(b'\r')
    try big_line.Push(b'\n')
    big_lim := Limits(
        max_bulk_bytes: DefaultMaxBulkBytes,
        max_collection_len: DefaultMaxCollectionLen,
        max_depth: DefaultMaxDepth,
        max_line_bytes: 524_288,
    )
    var rx_big := try RespReader.New(alloc, big_lim)
    defer rx_big.Free(alloc)
    t_big := OneByteTransport(state: Mutex[(data: []u8, pos: int)].New((
        data: big_line.Done()[..],
        pos: 0,
    )))
    c_big := try net.NewConn[OneByteTransport](sys.heap, t_big)
    defer c_big.Abandon()
    v_big := try rx_big.ReadValue(alloc, &a, sys.io, TransportRef.Plain(conn: &c_big))
    Assert((try v_big.AsStr()).Len() == 300_000)
    Assert(rx_big.buf.Cap() > MaxIdleBufCap)
    rx_big.ShrinkIfIdle(alloc)
    Assert(rx_big.buf.Cap() == DefaultRxCap && rx_big.buf.Len() == DefaultRxCap)
}

test "EncodeSetInto validates conflicting and non-positive SetOpts" (sys: &System) {
    alloc := sys.heap.Alloc()
    var dst := HeapList[u8].New(alloc)
    defer dst.Free(alloc)

    bad_opts: [4]SetOpts = [
        SetOpts(nx: true, xx: true, ..zero),
        SetOpts(ex: some(time.Seconds(10)), keep_ttl: true, ..zero),
        SetOpts(ex: some(time.Nanos(0)), ..zero),
        SetOpts(px: some(time.Millis(-5)), ..zero),
    ]
    for o in bad_opts {
        dst.Clear()
        var rejected := false
        EncodeSetInto(alloc, mut dst, "k", b"v", &o) else e {
            rejected = match e {
                ProtocolError(..) { true }
                _ { false }
            }
        }
        Assert(rejected)
    }
}
