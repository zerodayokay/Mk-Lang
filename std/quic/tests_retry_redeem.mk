// Why: a Retry token proves the client's address once; if a captured token
// could be presented again within its lifetime, it would open connection
// after connection without the address check (RFC 9000 8.1.4). The memory
// that prevents it must stay bounded under a flood of tokens.
//
// What: tests for RetryTokenKey.Redeem: a token is valid once, a failed
// presentation does not spend it, VerifyRetryToken stays non-spending, the
// table never grows past RetryRedeemCap, and a token that left the table, or
// was issued before one that did, is still refused. Through an Endpoint: a
// token opens one connection, a replay under a new DCID is answered with
// INVALID_TOKEN and opens none, a retransmitted Initial still reaches its
// connection, and a token whose Initial was dropped at the half-open limit
// is not spent.
//
// How: tokens are made with MakeRetryToken over a std.sim Io at chosen issue
// times and redeemed at a fixed now within their lifetime, for IPv4 and IPv6
// clients. The endpoint tests mint tokens with the endpoint's own key, seal
// client Initials that carry them, hand them to DispatchWithEp from a bound
// std.sim socket's address, and read the counts under the endpoint's lock
// and the reply from the socket.

import std.crypto
import std.encoding
import std.net
import std.sim
import std.time
import std.tls
import std.x509

RrV4(d: u8, port: u16): net.Addr {
    return net.Addr(ip: [198, 51, 100, d, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0], port, v6: false)
}

RrV6(d: u8, port: u16): net.Addr {
    return net.Addr(
        ip: [0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, d],
        port,
        v6: true,
    )
}

RrValid(r: RetryTokenResult): bool {
    return match r {
        .Valid { true }
        _ { false }
    }
}

RrInvalid(r: RetryTokenResult): bool {
    return match r {
        .InvalidRetry { true }
        _ { false }
    }
}

test "a redeemed Retry token is refused when presented again" (sys: &System) {
    var clk := try sim.Sim.New(sys.arena, 1)
    defer clk.Free()
    io := clk.Io()
    var key := try RetryTokenKey.New(io)
    defer key.Wipe()
    odcid := CidFromSlice(b"\x83\x94\xc8\xf0\x3e\x51\x57\x08")
    clients: [2]net.Addr = [RrV4(7, 443), RrV6(7, 443)]
    base: i64 = 50_000_000_000
    for k in 0..2 {
        cli := clients[k]
        var tok: [MaxRetryTokenLen]u8 = [0; MaxRetryTokenLen]
        n := MakeRetryToken(io, &key, &cli, &odcid, base, mut tok)
        Assert(n > 0)
        // VerifyRetryToken does not spend a token: it is checked before the
        // connection is made, and again when it is.
        Assert(RrValid(VerifyRetryToken(&key, tok[0..n], &cli, base + 1, RetryTokenMaxAgeNs)))
        Assert(RrValid(VerifyRetryToken(&key, tok[0..n], &cli, base + 1, RetryTokenMaxAgeNs)))
        match key.Redeem(tok[0..n], &cli, base + 2, RetryTokenMaxAgeNs) {
            .Valid(odcid: got) { Assert(CidEqual(&got, &odcid)) }
            _ { Assert(false) }
        }
        Assert(key.seen_n == k + 1)
        for r in 0..3 {
            Assert(RrInvalid(key.Redeem(tok[0..n], &cli, base + 3 + i64(r), RetryTokenMaxAgeNs)))
        }
        Assert(key.seen_n == k + 1)
    }
}

test "a Retry token that fails its check is not spent" (sys: &System) {
    var clk := try sim.Sim.New(sys.arena, 1)
    defer clk.Free()
    io := clk.Io()
    var key := try RetryTokenKey.New(io)
    defer key.Wipe()
    odcid := CidFromSlice(b"\x01\x02\x03\x04\x05\x06\x07\x08")
    cli := RrV4(9, 5000)
    base: i64 = 70_000_000_000
    var tok: [MaxRetryTokenLen]u8 = [0; MaxRetryTokenLen]
    n := MakeRetryToken(io, &key, &cli, &odcid, base, mut tok)
    Assert(n > 0)
    var bad: [MaxRetryTokenLen]u8 = [0; MaxRetryTokenLen]
    (mut bad[0..n]).CopyFrom(tok[0..n])
    bad[n - 1] = bad[n - 1] ^ 0x80

    // Table: another IP, another port, the other family, too old, issued in
    // the future, tampered.
    other_ip := RrV4(10, 5000)
    other_port := RrV4(9, 5001)
    other_fam := RrV6(9, 5000)
    Assert(RrInvalid(key.Redeem(tok[0..n], &other_ip, base, RetryTokenMaxAgeNs)))
    Assert(RrInvalid(key.Redeem(tok[0..n], &other_port, base, RetryTokenMaxAgeNs)))
    Assert(RrInvalid(key.Redeem(tok[0..n], &other_fam, base, RetryTokenMaxAgeNs)))
    Assert(RrInvalid(key.Redeem(
        tok[0..n],
        &cli,
        base + RetryTokenMaxAgeNs + 1,
        RetryTokenMaxAgeNs,
    )))
    Assert(RrInvalid(key.Redeem(tok[0..n], &cli, base - 1, RetryTokenMaxAgeNs)))
    Assert(RrInvalid(key.Redeem(bad[0..n], &cli, base, RetryTokenMaxAgeNs)))
    var unk: [16]u8 = [0x01; 16]
    match key.Redeem(&unk, &cli, base, RetryTokenMaxAgeNs) {
        .NotRetry {}
        _ { Assert(false) }
    }
    Assert(key.seen_n == 0 && !key.has_floor)

    // The rightful client still redeems it, once.
    Assert(RrValid(key.Redeem(tok[0..n], &cli, base + 1, RetryTokenMaxAgeNs)))
    Assert(RrInvalid(key.Redeem(tok[0..n], &cli, base + 2, RetryTokenMaxAgeNs)))
}

test "the redeemed-token table stays bounded and still refuses every replay" (sys: &System) {
    var clk := try sim.Sim.New(sys.arena, 1)
    defer clk.Free()
    io := clk.Io()
    var key := try RetryTokenKey.New(io)
    defer key.Wipe()
    odcid := CidFromSlice(b"\xaa\xbb\xcc\xdd")
    cli := RrV4(20, 6000)
    base: i64 = 90_000_000_000
    now: i64 = base + 1_000_000_000
    total := RetryRedeemCap + 64
    var early: [64][MaxRetryTokenLen]u8 = [[0; MaxRetryTokenLen]; 64]
    var early_n: [64]int = [0; 64]
    var last: [MaxRetryTokenLen]u8 = [0; MaxRetryTokenLen]
    var last_n := 0
    for i in 0..total {
        var tok: [MaxRetryTokenLen]u8 = [0; MaxRetryTokenLen]
        n := MakeRetryToken(io, &key, &cli, &odcid, base + i64(i), mut tok)
        Assert(n > 0)
        Assert(RrValid(key.Redeem(tok[0..n], &cli, now, RetryTokenMaxAgeNs)))
        Assert(RrInvalid(key.Redeem(tok[0..n], &cli, now, RetryTokenMaxAgeNs)))
        Assert(key.seen_n <= RetryRedeemCap)
        if i < 64 {
            (mut early[i][0..n]).CopyFrom(tok[0..n])
            early_n[i] = n
        }
        (mut last[0..n]).CopyFrom(tok[0..n])
        last_n = n
    }
    Assert(key.seen_n == RetryRedeemCap)
    // The first 64 left the table; the floor covers them.
    Assert(key.has_floor && key.floor_ns == base + 63)
    for i in 0..64 {
        Assert(RrInvalid(key.Redeem(early[i][0..early_n[i]], &cli, now, RetryTokenMaxAgeNs)))
    }
    Assert(RrInvalid(key.Redeem(last[0..last_n], &cli, now, RetryTokenMaxAgeNs)))
    Assert(key.seen_n == RetryRedeemCap)
}

test "a Retry token issued no later than one that left the table is refused" (sys: &System) {
    var clk := try sim.Sim.New(sys.arena, 1)
    defer clk.Free()
    io := clk.Io()
    var key := try RetryTokenKey.New(io)
    defer key.Wipe()
    odcid := CidFromSlice(b"\x10\x20\x30\x40\x50\x60\x70\x80")
    cli := RrV6(3, 7000)
    base: i64 = 110_000_000_000
    now: i64 = base + 5_000_000_000

    // Issued first but presented last.
    var slow: [MaxRetryTokenLen]u8 = [0; MaxRetryTokenLen]
    slow_n := MakeRetryToken(io, &key, &cli, &odcid, base, mut slow)
    // Issued at the same instant as the first token to leave the table.
    var tie: [MaxRetryTokenLen]u8 = [0; MaxRetryTokenLen]
    tie_n := MakeRetryToken(io, &key, &cli, &odcid, base + 10, mut tie)
    Assert(slow_n > 0 && tie_n > 0)

    for i in 0..RetryRedeemCap {
        var tok: [MaxRetryTokenLen]u8 = [0; MaxRetryTokenLen]
        n := MakeRetryToken(io, &key, &cli, &odcid, base + 10 + i64(i), mut tok)
        Assert(RrValid(key.Redeem(tok[0..n], &cli, now, RetryTokenMaxAgeNs)))
    }
    Assert(!key.has_floor)

    // A full table and a token older than everything in it: it is valid this
    // once and is not stored; the floor rises to it instead.
    var older: [MaxRetryTokenLen]u8 = [0; MaxRetryTokenLen]
    older_n := MakeRetryToken(io, &key, &cli, &odcid, base + 5, mut older)
    Assert(RrValid(key.Redeem(older[0..older_n], &cli, now, RetryTokenMaxAgeNs)))
    Assert(key.has_floor && key.floor_ns == base + 5)
    Assert(RrInvalid(key.Redeem(older[0..older_n], &cli, now, RetryTokenMaxAgeNs)))
    Assert(RrInvalid(key.Redeem(slow[0..slow_n], &cli, now, RetryTokenMaxAgeNs)))

    // A newer token evicts the one issued at base + 10.
    var newer: [MaxRetryTokenLen]u8 = [0; MaxRetryTokenLen]
    newer_n := MakeRetryToken(io, &key, &cli, &odcid, base + 4_000_000_000, mut newer)
    Assert(RrValid(key.Redeem(newer[0..newer_n], &cli, now, RetryTokenMaxAgeNs)))
    Assert(key.floor_ns == base + 10)
    Assert(key.seen_n == RetryRedeemCap)
    // Never redeemed, but issued at the evicted token's instant: refused.
    Assert(RrInvalid(key.Redeem(tie[0..tie_n], &cli, now, RetryTokenMaxAgeNs)))
    // VerifyRetryToken still reads it as a well-formed live token.
    Assert(RrValid(VerifyRetryToken(&key, tie[0..tie_n], &cli, now, RetryTokenMaxAgeNs)))
    Assert(RrInvalid(key.Redeem(newer[0..newer_n], &cli, now, RetryTokenMaxAgeNs)))
}

// RrInitial seals a client Initial from scid to dcid carrying token into out,
// a zeroed 1,200-byte datagram.
RrInitial(dcid: &Cid, scid: &Cid, token: []u8, out: mut []u8, now: time.Instant) {
    for i in 0..out.Len() {
        out[i] = 0
    }
    var k := KeyRing.New(dcid, true)
    pn_len := EncodePnLen(0, -1)
    msg := b"\x06\x00\x04test"
    var pbuf: [256]u8 = [0; 256]
    (mut pbuf[0..msg.Len()]).CopyFrom(msg)
    plen := PadPlain(mut pbuf, msg.Len(), pn_len, 0)
    hdr := WriteLongHeader(out, PktInitial, dcid, scid, token, plen + 16, 0, pn_len).Must()
    _ = k.SealPacket(
        Space.Initial,
        0,
        hdr.header_len,
        hdr.pn_offset,
        pn_len,
        pbuf[0..plen],
        out,
        now,
        time.Millis(10),
    ).Must()
    k.Wipe()
}

// RrMint makes the token a Retry from ep to client would carry for the
// Initial whose DCID was odcid; its length is the result.
RrMint(ep: &Endpoint, io: Io, client: &net.Addr, odcid: &Cid, out: mut []u8): int {
    var g := ep.core.Ref().st.Lock(io.NoCancel()).Must()
    n := MakeRetryToken(io, &g.Ref().retry_key, client, odcid, InstantNanos(time.Now(io)), out)
    g.Unlock()
    return n
}

// RrCounts reads ep's half_open, accept queue length and live connection
// slots, and whether cid routes to a connection.
RrCounts(
    ep: &Endpoint,
    io: Io,
    cid: &Cid,
): (half_open: int, queued: int, alive: int, routed: bool) {
    var g := ep.core.Ref().st.Lock(io.NoCancel()).Must()
    s := g.Ref()
    var alive := 0
    for sl in s.slots.Items() {
        if sl.alive {
            alive += 1
        }
    }
    routed := s.demux.Lookup(cid).IsSome()
    ho := s.half_open
    q := s.accept_q.Len()
    g.Unlock()
    return (half_open: ho, queued: q, alive, routed)
}

// RrInvalidTokenClose reports whether pkt is a server Initial to cid, opened
// with the client Initial keys of dcid, that closes with INVALID_TOKEN.
RrInvalidTokenClose(pkt: mut []u8, dcid: &Cid, cid: &Cid): bool {
    var pn_off := -1
    var to := Cid(b: [0; MaxCidLen], n: 0)
    if parsed := ParsePacket(pkt[..], LocalCidLen) {
        match parsed {
            .Long(hdr, ..) {
                if hdr.kind == PktInitial {
                    pn_off = hdr.pn_offset
                    to = hdr.dcid
                }
            }
            _ {}
        }
    }
    if pn_off < 0 || !CidEqual(&to, cid) {
        return false
    }
    var k := KeyRing.New(dcid, true)
    defer k.Wipe()
    var plain: [256]u8 = [0; 256]
    op := k.OpenLong(Space.Initial, pkt, pn_off, -1, mut plain) else return false
    opened := op else return false
    var ranges: [4]AckRange = [AckRange(lo: 0, hi: 0); 4]
    var it := FrameIter.New(plain[0..opened.plain_len], true)
    for {
        f := it.Next(mut ranges) else return false
        fr := f else return false
        match fr {
            .ConnectionClose(code, app, ..) { return code == ErrInvalidToken && !app }
            .Padding {}
            _ { return false }
        }
    }
}

test "an endpoint opens one connection per Retry token and answers a replay under a new DCID with INVALID_TOKEN" (sys: &System) {
    a := sys.arena
    h := sys.heap
    var clk := try sim.Sim.New(a, 95)
    defer clk.Free()
    io := clk.Io()
    certs := (try x509.ParsePem(a, QtLeafPem)).Done()
    blocks := try encoding.ParsePem(a, QtKeyPem)
    key := try crypto.ParsePrivateKey(blocks[0].der)
    ids: [1]tls.Identity = [tls.Identity(chain: certs[..], key: &key)]
    var tls_srv := tls.DefaultConfig
    tls_srv.identities = &ids
    var scfg := DefaultConfig
    scfg.tls = some(&tls_srv)
    var ep := try Endpoint.Listen(h, io, &scfg, "127.0.0.1:0", "h3")
    defer ep.EpAbandon()
    var sock := try net.Bind(io, "127.0.0.1:0")
    defer sock.Close()
    from := TestV4(127, 0, 0, 1, Trunc[u16](sock.Port()))

    odcid := CidFromSlice(b"\x11\x12\x13\x14\x15\x16\x17\x18")
    rscid := CidFromSlice(b"\x21\x22\x23\x24\x25\x26\x27\x28")
    cscid := CidFromSlice(b"\xc1\xc2\xc3\xc4\xc5\xc6\xc7\xc8")
    var tok: [MaxRetryTokenLen]u8 = [0; MaxRetryTokenLen]
    n := RrMint(&ep, io, &from, &odcid, mut tok)
    Assert(n > 0)
    var d: [MinInitialDatagramLen]u8 = [0; MinInitialDatagramLen]

    // The client's Initial to the Retry's SCID opens the connection.
    RrInitial(&rscid, &cscid, tok[0..n], mut d, time.Now(io))
    DispatchWithEp(&ep.core, io, &d, from)
    c1 := RrCounts(&ep, io, &rscid)
    Assert(c1.half_open == 1 && c1.queued == 1 && c1.alive == 1 && c1.routed)

    // A retransmission of it reaches that connection and opens no other.
    DispatchWithEp(&ep.core, io, &d, from)
    c2 := RrCounts(&ep, io, &rscid)
    Assert(c2.half_open == 1 && c2.queued == 1 && c2.alive == 1 && c2.routed)

    // The same token under DCIDs the endpoint does not know, from the address
    // it was issued to: no connection, INVALID_TOKEN each time.
    for r in 0..3 {
        var fb: [8]u8 = [0x31; 8]
        fb[7] = Trunc[u8](r)
        fresh := CidFromSlice(&fb)
        RrInitial(&fresh, &cscid, tok[0..n], mut d, time.Now(io))
        DispatchWithEp(&ep.core, io, &d, from)
        c3 := RrCounts(&ep, io, &fresh)
        Assert(c3.half_open == 1 && c3.queued == 1 && c3.alive == 1 && !c3.routed)
        var rx: [MaxSendDatagram]u8 = [0; MaxSendDatagram]
        scope sc := io.Scope() {
            sc.CancelAfter(time.Seconds(1))
            got := try sock.Recv(io, mut rx)
            Assert(RrInvalidTokenClose(mut rx[0..got.n], &fresh, &cscid))
        }
    }

    // Another Retry to the same address gives another token, which opens one
    // more connection: a token is spent, not the address.
    odcid2 := CidFromSlice(b"\x41\x42\x43\x44\x45\x46\x47\x48")
    rscid2 := CidFromSlice(b"\x51\x52\x53\x54\x55\x56\x57\x58")
    var tok2: [MaxRetryTokenLen]u8 = [0; MaxRetryTokenLen]
    n2 := RrMint(&ep, io, &from, &odcid2, mut tok2)
    Assert(n2 > 0)
    RrInitial(&rscid2, &cscid, tok2[0..n2], mut d, time.Now(io))
    DispatchWithEp(&ep.core, io, &d, from)
    c4 := RrCounts(&ep, io, &rscid2)
    Assert(c4.half_open == 2 && c4.queued == 2 && c4.alive == 2 && c4.routed)
}

test "a Retry token whose Initial the endpoint dropped at its half-open limit still opens the connection" (sys: &System) {
    a := sys.arena
    h := sys.heap
    var clk := try sim.Sim.New(a, 96)
    defer clk.Free()
    io := clk.Io()
    certs := (try x509.ParsePem(a, QtLeafPem)).Done()
    blocks := try encoding.ParsePem(a, QtKeyPem)
    key := try crypto.ParsePrivateKey(blocks[0].der)
    ids: [1]tls.Identity = [tls.Identity(chain: certs[..], key: &key)]
    var tls_srv := tls.DefaultConfig
    tls_srv.identities = &ids
    var scfg := DefaultConfig
    scfg.tls = some(&tls_srv)
    scfg.half_open = 1
    var ep := try Endpoint.Listen(h, io, &scfg, "127.0.0.1:0", "h3")
    defer ep.EpAbandon()
    from := TestV4(127, 0, 0, 1, 44101)
    var d: [MinInitialDatagramLen]u8 = [0; MinInitialDatagramLen]

    // A first client takes the only half-open place.
    first := CidFromSlice(b"\x61\x62\x63\x64\x65\x66\x67\x68")
    fscid := CidFromSlice(b"\xd1\xd2\xd3\xd4\xd5\xd6\xd7\xd8")
    RrInitial(&first, &fscid, b"", mut d, time.Now(io))
    DispatchWithEp(&ep.core, io, &d, TestV4(127, 0, 0, 1, 44100))
    c0 := RrCounts(&ep, io, &first)
    Assert(c0.half_open == 1 && c0.queued == 1 && c0.routed)

    // The token's Initial is dropped: nothing is opened, nothing is spent.
    odcid := CidFromSlice(b"\x71\x72\x73\x74\x75\x76\x77\x78")
    rscid := CidFromSlice(b"\x81\x82\x83\x84\x85\x86\x87\x88")
    cscid := CidFromSlice(b"\xe1\xe2\xe3\xe4\xe5\xe6\xe7\xe8")
    var tok: [MaxRetryTokenLen]u8 = [0; MaxRetryTokenLen]
    n := RrMint(&ep, io, &from, &odcid, mut tok)
    Assert(n > 0)
    RrInitial(&rscid, &cscid, tok[0..n], mut d, time.Now(io))
    DispatchWithEp(&ep.core, io, &d, from)
    c1 := RrCounts(&ep, io, &rscid)
    Assert(c1.half_open == 1 && c1.queued == 1 && !c1.routed)
    var g := ep.core.Ref().st.Lock(io.NoCancel()).Must()
    Assert(g.Ref().retry_key.seen_n == 0)
    item := g.Mut().accept_q.Pop()
    g.Unlock()

    // Once the place is free, the client's retransmission opens it.
    AcceptEntry(conn: packed, ..) := item.Must()
    packed.Unpack(h).MuxAbandon()
    c2 := RrCounts(&ep, io, &rscid)
    Assert(c2.half_open == 0 && c2.queued == 0 && !c2.routed)
    DispatchWithEp(&ep.core, io, &d, from)
    c3 := RrCounts(&ep, io, &rscid)
    Assert(c3.half_open == 1 && c3.queued == 1 && c3.routed)
    var g2 := ep.core.Ref().st.Lock(io.NoCancel()).Must()
    Assert(g2.Ref().retry_key.seen_n == 1)
    g2.Unlock()
}
