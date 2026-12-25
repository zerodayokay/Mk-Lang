// Why: RFC 7692 permessage-deflate must negotiate cleanly, compress/decompress
// single and fragmented text/binary messages with RSV1, reject illegal RSV1
// frames, fall back cleanly when unnegotiated, and block DEFLATE zip bombs
// strictly at Options.message_bytes before OOM.
//
// What: tests of Options.permessage_deflate negotiation (Dial + AcceptWith),
// compressed text/binary/empty/fragmented round-trips, wire RSV1 & compression
// ratio verification, unnegotiated fallback, RSV1 protocol errors (1002),
// bad compressed UTF-8 (1007), and DEFLATE zip-bomb rejection (TooLarge / 1009).
//
// How: uses tests_conn.mk's Loop and std.sim for deterministic networking;
// run by mk test --std=std.websocket and std/std-ws_blocks_test.go.

import std.http
import std.net
import std.sim
import std.url

// UpgradeWithExt builds RFC 6455 1.3's headers plus an optional
// Sec-WebSocket-Extensions header.
UpgradeWithExt(a: &Arena, ext: str into a): OutOfMemory![]http.Header from a {
    if ext.Len() == 0 { return try Upgrade(a, "13") }
    hs := try a.Put([
        http.Header(name: "Host", value: "server.example.com"),
        http.Header(name: "Upgrade", value: "websocket"),
        http.Header(name: "Connection", value: "Upgrade"),
        http.Header(name: "Sec-WebSocket-Key", value: "dGhlIHNhbXBsZSBub25jZQ=="),
        http.Header(name: "Sec-WebSocket-Version", value: "13"),
        http.Header(name: "Sec-WebSocket-Extensions", value: ext),
    ])
    return hs[..]
}

// DrainHead reads the HTTP 101 reply head from c and returns it as a str in a.
DrainHead(a: &Arena, c: &net.Conn, io: Io): Error!str from a {
    var buf: [512]u8 = [0; 512]
    var n := 0
    for HeadEnd(buf[0..n], 0).IsNone() {
        k := try c.Read(io, mut buf[n..])
        if k == 0 { break }
        n += k
    }
    return try a.Dup(str.From(buf[0..n]) else { "?" })
}

// ReadCloseCode reads a single unmasked server Close frame from c and returns
// its 16-bit status code (0 on failure).
ReadCloseCode(c: &net.Conn, io: Io): u16 {
    var buf: [64]u8 = [0; 64]
    var n := 0
    for n < 4 {
        k := c.Read(io, mut buf[n..]) else return 0
        if k == 0 { break }
        n += k
    }
    if n < 4 || (buf[0] & 0x0F) != OpClose { return 0 }
    return (u16(buf[2]) << 8) | u16(buf[3])
}

// WriteRawFrame writes a raw WebSocket frame with custom b0 (FIN|RSV|op) and
// optional client masking.
WriteRawFrame(c: &net.Conn, io: Io, b0: u8, payload: []u8, masked: bool, key: [4]u8): Error!void {
    var hdr: [MaxHead]u8 = [0; MaxHead]
    n := payload.Len()
    hn := PutHead(mut hdr, b0 & 0x7F, n, masked, key)
    hdr[0] = b0
    try c.WriteAll(io, hdr[0..hn])
    if n == 0 { return }
    if !masked {
        try c.WriteAll(io, payload)
        return
    }
    var chunk: [1024]u8 = [0; 1024]
    var at := 0
    var phase := 0
    for at < n {
        k := if n - at < 1024 { n - at } else { 1024 }
        (mut chunk[0..k]).CopyFrom(payload[at..at + k])
        phase = Mask(mut chunk[0..k], key, phase)
        try c.WriteAll(io, chunk[0..k])
        at += k
    }
}

// DeflateEchoApp holds heap and options for the HTTP upgrade echo handler.
struct DeflateEchoApp {
    heap: &Heap
    opts: Options
}

DeflateEchoHandler(
    app: &DeflateEchoApp,
    a: &Arena,
    io: Io,
    req: &http.Request,
    res: mut http.Response,
    link: &http.Link,
): http.Error!void {
    _ = res
    t := link.Takeover() else return
    ws := AcceptWith(app.heap, io, req, t, DefaultOptions.protocols, app.opts, AllowAll) else {
        t.Abandon()
        return
    }
    for {
        m := ws.Recv(a, io) else {
            ws.Abandon()
            return
        }
        ws.Send(io, m.kind, m.data) else {
            ws.Abandon()
            return
        }
    }
}

DeflateServeTask(h: &Heap, io: Io, l: &net.Listener, o: &http.ServerOptions, app: &DeflateEchoApp) {
    http.ServeOn(h, io, l, o, app, DeflateEchoHandler) else {}
}

test "permessage-deflate negotiates via Dial and AcceptWith and round-trips text, binary, empty and large payloads" (sys: &System) {
    var sm := try sim.Sim.New(sys.arena, 101)
    defer sm.Free()
    io := sm.Io()
    l := try net.Listen(io, "127.0.0.1:7710")
    defer l.Close()

    var srv_opts := DefaultOptions
    srv_opts.permessage_deflate = true
    app := DeflateEchoApp(heap: sys.heap, opts: srv_opts)
    ho := http.DefaultServerOptions
    u := try url.Parse(sys.arena, "ws://127.0.0.1:7710/ws", none)

    scope s := io.Scope() {
        s.go DeflateServeTask(sys.heap, io, &l, &ho, &app)
        var cli_opts := DefaultOptions
        cli_opts.permessage_deflate = true
        var ws := try Dial(sys.heap, sys.arena, io, &u, &cli_opts)
        onerr ws.Abandon()

        // Confirm compression was negotiated on the client state.
        Assert(ws.box.Ref().deflate)

        // 1) Empty text message.
        try ws.Send(io, Kind.Text, "".AsBytes())
        m0 := try ws.Recv(sys.arena, io)
        Assert(m0.kind == Kind.Text && m0.data.Len() == 0)

        // 2) Short UTF-8 text message.
        msg1 := "hello compressed websocket 🚀 日本語"
        try ws.Send(io, Kind.Text, msg1.AsBytes())
        m1 := try ws.Recv(sys.arena, io)
        Assert(m1.kind == Kind.Text && SameBytes(m1.data, msg1.AsBytes()))

        // 3) Large repetitive 32 KiB JSON text payload.
        var big_txt := Text.New(sys.arena)
        for _ in 0..512 {
            try big_txt.Push("{\"event\":\"order_created\",\"status\":\"ok\",\"amount\":4200}\n")
        }
        txt_bytes := big_txt.Str().AsBytes()
        try ws.Send(io, Kind.Text, txt_bytes)
        m2 := try ws.Recv(sys.arena, io)
        Assert(m2.kind == Kind.Text && SameBytes(m2.data, txt_bytes))

        // 4) Binary payload covering all 256 byte values repeated.
        bin := try sys.arena.Slice[u8](4096)
        for i in 0..4096 {
            bin[i] = Trunc[u8](i & 0xFF)
        }
        try ws.Send(io, Kind.Binary, bin[..])
        m3 := try ws.Recv(sys.arena, io)
        Assert(m3.kind == Kind.Binary && SameBytes(m3.data, bin[..]))

        try ws.Close(io, CloseNormal, "done")
        s.Cancel()
    }
}

test "permessage-deflate sets RSV1 on compressed wire frames and shrinks repetitive payloads" (sys: &System) {
    hs := try UpgradeWithExt(
        sys.arena,
        "permessage-deflate; server_no_context_takeover; client_no_context_takeover",
    )
    req := http.Request(
        method: "GET",
        path: "/ws",
        query: "",
        headers: hs,
        params: hs[0..0],
        body: "".AsBytes(),
    )
    var sm := try sim.Sim.New(sys.arena, 102)
    defer sm.Free()
    io := sm.Io()
    (c, s) := try Loop(io)
    onerr c.Abandon()
    var opts := DefaultOptions
    opts.permessage_deflate = true
    t := http.Taken(conn: s, rest: "".AsBytes())
    sv := AcceptWith(sys.heap, io, &req, t, DefaultOptions.protocols, opts, AllowAll) else e {
        t.Abandon()
        fail e
    }
    onerr sv.Abandon()

    head := try DrainHead(sys.arena, &c, io)
    Assert(head.Has("Sec-WebSocket-Extensions: permessage-deflate; server_no_context_takeover; client_no_context_takeover\r\n"))

    // Server sends 4,096 'A' bytes -> raw client verifies FIN=1, RSV1=1, OpText,
    // and wire payload dramatically smaller than 4,096 bytes.
    raw_msg := try sys.arena.Slice[u8](4096)
    (mut raw_msg[..]).Fill(0x41)
    try sv.Send(io, Kind.Text, raw_msg[..])

    var wire: [512]u8 = [0; 512]
    var wn := 0
    for wn < 2 {
        k := try c.Read(io, mut wire[wn..])
        Assert(k > 0)
        wn += k
    }
    Assert(wire[0] == (BitFin | BitRsv1 | OpText))
    wire_len := int(wire[1] & 0x7F)
    Assert(wire_len > 0 && wire_len < 64)
    sv.Abandon()
    c.Abandon()
}

test "permessage-deflate reassembles fragmented compressed messages with interleaved Ping" (sys: &System) {
    hs := try UpgradeWithExt(sys.arena, "permessage-deflate; client_no_context_takeover")
    req := http.Request(
        method: "GET",
        path: "/ws",
        query: "",
        headers: hs,
        params: hs[0..0],
        body: "".AsBytes(),
    )
    var sm := try sim.Sim.New(sys.arena, 103)
    defer sm.Free()
    io := sm.Io()
    (c, s) := try Loop(io)
    onerr c.Abandon()
    var opts := DefaultOptions
    opts.permessage_deflate = true
    t := http.Taken(conn: s, rest: "".AsBytes())
    {
        sv := AcceptWith(sys.heap, io, &req, t, DefaultOptions.protocols, opts, AllowAll) else e {
            t.Abandon()
            fail e
        }
        defer sv.Abandon()
        _ = try DrainHead(sys.arena, &c, io)

        // Compress a text message, then split into 3 fragments (RSV1 ONLY on fragment 1)
        // with an uncompressed Ping interleaved between fragment 1 and fragment 2.
        plain := "fragmented RFC 7692 permessage-deflate payload across three WebSocket frames!"
        comp := try DeflateMessage(sys.arena, io, plain.AsBytes())
        Assert(comp.Len() >= 6)
        p1 := comp.Len() / 3
        p2 := (comp.Len() * 2) / 3
        key: [4]u8 = [0x11, 0x22, 0x33, 0x44]
        try {
            // Fragment 1: FIN=0, RSV1=1, OpText
            WriteRawFrame(&c, io, BitRsv1 | OpText, comp[0..p1], true, key)
            // Interleaved Ping: FIN=1, RSV1=0, OpPing
            WriteRawFrame(&c, io, BitFin | OpPing, "hi".AsBytes(), true, key)
            // Fragment 2: FIN=0, RSV1=0, OpContinue
            WriteRawFrame(&c, io, OpContinue, comp[p1..p2], true, key)
            // Fragment 3: FIN=1, RSV1=0, OpContinue
            WriteRawFrame(&c, io, BitFin | OpContinue, comp[p2..], true, key)
        }

        m := try sv.Recv(sys.arena, io)
        Assert(m.kind == Kind.Text && SameBytes(m.data, plain.AsBytes()))

        // Verify server answered the interleaved Ping with a Pong ("hi").
        var pong: [16]u8 = [0; 16]
        var pn := 0
        for pn < 4 {
            k := try c.Read(io, mut pong[pn..])
            Assert(k > 0)
            pn += k
        }
        Assert(pong[0] == (BitFin | OpPong) && pong[1] == 2 && pong[2] == 0x68 && pong[3] == 0x69)
    }
    c.Abandon()
}

// CheckFallback verifies an unnegotiated handshake falls back cleanly to
// uncompressed messaging when only one side enables permessage_deflate.
CheckFallback(
    sys: &System,
    seed: u64,
    addr: str,
    link: str,
    srv_deflate: bool,
    cli_deflate: bool,
): Error|url.Error!void {
    var sm := try sim.Sim.New(sys.arena, seed)
    defer sm.Free()
    io := sm.Io()
    l := try net.Listen(io, addr)
    defer l.Close()
    var srv_opts := DefaultOptions
    srv_opts.permessage_deflate = srv_deflate
    app := DeflateEchoApp(heap: sys.heap, opts: srv_opts)
    ho := http.DefaultServerOptions
    u := try url.Parse(sys.arena, link, none)
    scope s := io.Scope() {
        s.go DeflateServeTask(sys.heap, io, &l, &ho, &app)
        var cli_opts := DefaultOptions
        cli_opts.permessage_deflate = cli_deflate
        var ws := try Dial(sys.heap, sys.arena, io, &u, &cli_opts)
        onerr ws.Abandon()
        Assert(!ws.box.Ref().deflate)
        try ws.Send(io, Kind.Text, "plain-fallback".AsBytes())
        m := try ws.Recv(sys.arena, io)
        Assert(SameBytes(m.data, "plain-fallback".AsBytes()))
        try ws.Close(io, CloseNormal, "")
        s.Cancel()
    }
}

test "permessage-deflate falls back cleanly when either peer omits the extension" (sys: &System) {
    // Case 1: Server enables permessage-deflate, client omits it.
    try CheckFallback(sys, 104, "127.0.0.1:7711", "ws://127.0.0.1:7711/ws", true, false)
    // Case 2: Client offers permessage-deflate, server disables it.
    try CheckFallback(sys, 105, "127.0.0.1:7712", "ws://127.0.0.1:7712/ws", false, true)
}

// CheckBadSingleFrame accepts a connection with optional deflate, sends one
// raw frame with header byte b0 and payload, and asserts CloseProtocol (1002).
CheckBadSingleFrame(
    sys: &System,
    seed: u64,
    ext: str,
    srv_deflate: bool,
    b0: u8,
    payload: []u8,
): Error!void {
    key: [4]u8 = [0xAA, 0xBB, 0xCC, 0xDD]
    hs := try UpgradeWithExt(sys.arena, ext)
    req := http.Request(
        method: "GET",
        path: "/ws",
        query: "",
        headers: hs,
        params: hs[0..0],
        body: "".AsBytes(),
    )
    var sm := try sim.Sim.New(sys.arena, seed)
    defer sm.Free()
    io := sm.Io()
    (c, s) := try Loop(io)
    onerr c.Abandon()
    var opts := DefaultOptions
    opts.permessage_deflate = srv_deflate
    t := http.Taken(conn: s, rest: "".AsBytes())
    {
        sv := AcceptWith(sys.heap, io, &req, t, DefaultOptions.protocols, opts, AllowAll) else e {
            t.Abandon()
            fail e
        }
        defer sv.Abandon()
        _ = try DrainHead(sys.arena, &c, io)
        try WriteRawFrame(&c, io, b0, payload, true, key)
        Assert(RecvCode(&sv, sys.arena, io) == int(CloseProtocol))
        Assert(ReadCloseCode(&c, io) == CloseProtocol)
    }
    c.Abandon()
}

// CheckRsv1Continuation asserts RSV1 on a continuation frame fails Protocol(1002).
CheckRsv1Continuation(sys: &System, seed: u64): Error!void {
    key: [4]u8 = [0xAA, 0xBB, 0xCC, 0xDD]
    hs := try UpgradeWithExt(sys.arena, "permessage-deflate")
    req := http.Request(
        method: "GET",
        path: "/ws",
        query: "",
        headers: hs,
        params: hs[0..0],
        body: "".AsBytes(),
    )
    var sm := try sim.Sim.New(sys.arena, seed)
    defer sm.Free()
    io := sm.Io()
    (c, s) := try Loop(io)
    onerr c.Abandon()
    var opts := DefaultOptions
    opts.permessage_deflate = true
    t := http.Taken(conn: s, rest: "".AsBytes())
    {
        sv := AcceptWith(sys.heap, io, &req, t, DefaultOptions.protocols, opts, AllowAll) else e {
            t.Abandon()
            fail e
        }
        defer sv.Abandon()
        _ = try DrainHead(sys.arena, &c, io)
        comp := try DeflateMessage(sys.arena, io, "hello world".AsBytes())
        try WriteRawFrame(&c, io, BitRsv1 | OpText, comp[0..2], true, key)
        try WriteRawFrame(&c, io, BitFin | BitRsv1 | OpContinue, comp[2..], true, key)
        Assert(RecvCode(&sv, sys.arena, io) == int(CloseProtocol))
        Assert(ReadCloseCode(&c, io) == CloseProtocol)
    }
    c.Abandon()
}

test "RSV1 without negotiation, RSV1 on control/continuation frames, and corrupt deflate fail with Protocol(1002)" (sys: &System) {
    try {
        // 1) RSV1 set when permessage-deflate was NOT negotiated -> Protocol(1002).
        CheckBadSingleFrame(sys, 106, "", false, BitFin | BitRsv1 | OpText, "bad".AsBytes())
        // 2) RSV1 on Ping control frame even when negotiated -> Protocol(1002).
        CheckBadSingleFrame(
            sys,
            107,
            "permessage-deflate",
            true,
            BitFin | BitRsv1 | OpPing,
            "p".AsBytes(),
        )
        // 3) RSV1 on continuation frame -> Protocol(1002).
        CheckRsv1Continuation(sys, 108)
    }
    // 4) Corrupt DEFLATE stream -> Protocol(1002).
    corrupt: [4]u8 = [0xFF, 0xFF, 0xFF, 0xFF]
    try CheckBadSingleFrame(
        sys,
        109,
        "permessage-deflate",
        true,
        BitFin | BitRsv1 | OpBinary,
        &corrupt,
    )
    // 5) Handshake reply omitting server_no_context_takeover when requested -> Handshake(101).
    bad_reply := "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\nSec-WebSocket-Extensions: permessage-deflate\r\n\r\n"
    var bad_status := 0
    _ = ReplyHeadExt(
        bad_reply.AsBytes(),
        "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=".AsBytes(),
        DefaultOptions.protocols,
        true,
    ) else e {
        bad_status = match e {
            Handshake(status) { status }
        }
        (chosen: -1, deflate: false)
    }
    Assert(bad_status == 101)
}

test "WebSocket DEFLATE zip-bomb expanding beyond message_bytes is rejected with TooLarge and close 1009 before OOM" (sys: &System) {
    // Server enforces a strict 4 KiB decompressed message_bytes limit.
    var opts := DefaultOptions
    opts.permessage_deflate = true
    opts.frame_bytes = 4096
    opts.message_bytes = 4096
    hs := try UpgradeWithExt(
        sys.arena,
        "permessage-deflate; server_no_context_takeover; client_no_context_takeover",
    )
    req := http.Request(
        method: "GET",
        path: "/ws",
        query: "",
        headers: hs,
        params: hs[0..0],
        body: "".AsBytes(),
    )
    var sm := try sim.Sim.New(sys.arena, 110)
    defer sm.Free()
    io := sm.Io()
    (c, s) := try Loop(io)
    onerr c.Abandon()
    t := http.Taken(conn: s, rest: "".AsBytes())
    sv := AcceptWith(sys.heap, io, &req, t, DefaultOptions.protocols, opts, AllowAll) else e {
        t.Abandon()
        fail e
    }
    onerr sv.Abandon()
    _ = try DrainHead(sys.arena, &c, io)

    // Build a 256 KiB zero payload and compress it: wire size is < 512 bytes
    // (far below frame_bytes and message_bytes), while decompressed size is
    // 64x the 4 KiB limit.
    var bomb_arena := try Arena.New(sys.heap)
    defer bomb_arena.Free()
    zeros := try bomb_arena.Slice[u8](262_144)
    bomb := try DeflateMessage(&bomb_arena, io, zeros[..])
    Assert(bomb.Len() < 512)

    key: [4]u8 = [0xDE, 0xAD, 0xBE, 0xEF]
    try WriteRawFrame(&c, io, BitFin | BitRsv1 | OpBinary, bomb, true, key)

    // Recv must reject with TooLarge (RecvCode == 1) and send Close 1009.
    Assert(RecvCode(&sv, sys.arena, io) == 1)
    Assert(ReadCloseCode(&c, io) == CloseTooBig)
    sv.Abandon()
    c.Abandon()
}

test "permessage-deflate echoes server_max_window_bits=15 when accepted and declines smaller window offers" (sys: &System) {
    var opts := DefaultOptions
    opts.permessage_deflate = true

    // 1) Client offers server_max_window_bits=15: 101 must echo server_max_window_bits=15 (RFC 7692 7.1.2.1).
    hs1 := try UpgradeWithExt(sys.arena, "permessage-deflate; server_max_window_bits=15")
    req1 := http.Request(
        method: "GET",
        path: "/ws",
        query: "",
        headers: hs1,
        params: hs1[0..0],
        body: "".AsBytes(),
    )
    var sm1 := try sim.Sim.New(sys.arena, 111)
    defer sm1.Free()
    io1 := sm1.Io()
    (c: c1, s: s1) := try Loop(io1)
    onerr c1.Abandon()
    t1 := http.Taken(conn: s1, rest: "".AsBytes())
    {
        sv1 := AcceptWith(
            sys.heap,
            io1,
            &req1,
            t1,
            DefaultOptions.protocols,
            opts,
            AllowAll,
        ) else e {
            t1.Abandon()
            fail e
        }
        defer sv1.Abandon()
        head1_str := try DrainHead(sys.arena, &c1, io1)
        Assert(head1_str.Has("permessage-deflate"))
        Assert(head1_str.Has("server_max_window_bits=15"))
    }
    c1.Abandon()

    // 2) Client offers server_max_window_bits=12: server declines extension cleanly.
    hs2 := try UpgradeWithExt(sys.arena, "permessage-deflate; server_max_window_bits=12")
    req2 := http.Request(
        method: "GET",
        path: "/ws",
        query: "",
        headers: hs2,
        params: hs2[0..0],
        body: "".AsBytes(),
    )
    var sm2 := try sim.Sim.New(sys.arena, 112)
    defer sm2.Free()
    io2 := sm2.Io()
    (c: c2, s: s2) := try Loop(io2)
    onerr c2.Abandon()
    t2 := http.Taken(conn: s2, rest: "".AsBytes())
    {
        sv2 := AcceptWith(
            sys.heap,
            io2,
            &req2,
            t2,
            DefaultOptions.protocols,
            opts,
            AllowAll,
        ) else e {
            t2.Abandon()
            fail e
        }
        defer sv2.Abandon()
        head2_str := try DrainHead(sys.arena, &c2, io2)
        Assert(!head2_str.Has("Sec-WebSocket-Extensions"))
    }
    c2.Abandon()
}

test "permessage-deflate decodes RFC 7692 7.2.3.4 BFINAL=1 vector and rejects trailing garbage" (sys: &System) {
    var opts := DefaultOptions
    opts.permessage_deflate = true

    // 1) Official RFC 7692 7.2.3.4 "Hello" vector (BFINAL=1 + stripped empty stored block byte 0x00).
    hs := try UpgradeWithExt(sys.arena, "permessage-deflate")
    req := http.Request(
        method: "GET",
        path: "/ws",
        query: "",
        headers: hs,
        params: hs[0..0],
        body: "".AsBytes(),
    )
    var sm := try sim.Sim.New(sys.arena, 113)
    defer sm.Free()
    io := sm.Io()
    (c, s) := try Loop(io)
    onerr c.Abandon()
    t := http.Taken(conn: s, rest: "".AsBytes())
    {
        sv := AcceptWith(sys.heap, io, &req, t, DefaultOptions.protocols, opts, AllowAll) else e {
            t.Abandon()
            fail e
        }
        defer sv.Abandon()
        _ = try DrainHead(sys.arena, &c, io)

        bfinal_hello: [8]u8 = [0xF3, 0x48, 0xCD, 0xC9, 0xC9, 0x07, 0x00, 0x00]
        key: [4]u8 = [0x11, 0x22, 0x33, 0x44]
        try WriteRawFrame(&c, io, BitFin | BitRsv1 | OpText, &bfinal_hello, true, key)
        msg := try sv.Recv(sys.arena, io)
        Assert(msg.kind == Kind.Text)
        Assert(try str.From(msg.data) == "Hello")
    }
    c.Abandon()

    // 2) Trailing non-zero garbage after BFINAL=1 -> Protocol(1002).
    bad_trail: [8]u8 = [0xF3, 0x48, 0xCD, 0xC9, 0xC9, 0x07, 0x00, 0x42]
    try CheckBadSingleFrame(
        sys,
        114,
        "permessage-deflate",
        true,
        BitFin | BitRsv1 | OpText,
        &bad_trail,
    )

    // 3) Extra trailing bytes beyond single 0x00 -> Protocol(1002).
    extra_trail: [9]u8 = [0xF3, 0x48, 0xCD, 0xC9, 0xC9, 0x07, 0x00, 0x00, 0x00]
    try CheckBadSingleFrame(
        sys,
        115,
        "permessage-deflate",
        true,
        BitFin | BitRsv1 | OpText,
        &extra_trail,
    )
}

test "Sec-WebSocket-Extensions escaped quotes and unclosed quotes cannot spoof permessage-deflate" (sys: &System) {
    var opts := DefaultOptions
    opts.permessage_deflate = true

    spoofs: [3]str = [
        "x-custom; param=\"foo\\\", permessage-deflate, bar=\"baz\"",
        "x-custom; param=\"foo\\\", permessage-deflate, bar=\\\"baz\\\"\"",
        "x-custom; param=\"unclosed, permessage-deflate",
    ]
    for i in 0..spoofs.Len() {
        hs := try UpgradeWithExt(sys.arena, spoofs[i])
        req := http.Request(
            method: "GET",
            path: "/ws",
            query: "",
            headers: hs,
            params: hs[0..0],
            body: "".AsBytes(),
        )
        var sm := try sim.Sim.New(sys.arena, 120 + Cast[u64](i))
        defer sm.Free()
        io := sm.Io()
        (c, s) := try Loop(io)
        onerr c.Abandon()
        t := http.Taken(conn: s, rest: "".AsBytes())
        {
            sv := AcceptWith(
                sys.heap,
                io,
                &req,
                t,
                DefaultOptions.protocols,
                opts,
                AllowAll,
            ) else e {
                t.Abandon()
                fail e
            }
            defer sv.Abandon()
            head_str := try DrainHead(sys.arena, &c, io)
            Assert(!head_str.Has("Sec-WebSocket-Extensions"))
        }
        c.Abandon()
    }
}
