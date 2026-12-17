// Why: before it validates a client's address, a server may send that
// address at most three times the bytes it received from it (RFC 9000 8.1);
// a byte credited twice, or from another address, lets a spoofed Initial
// turn the server into an amplifier.
//
// What: tests that a server Engine credits datagrams from the unvalidated
// peer address only (other ports, hosts and families give nothing), still
// credits a datagram from that address whose packets are all discarded, that
// only a datagram from that address lifts an amplification block (rearming
// the PTO timer, or running an overdue PTO at once), and that a connection an
// Endpoint creates credits its first Initial once and sends at most three
// times it.
//
// How: crafted client Initials over std.sim; budgets read with
// RemainingAmpBudget, sent bytes summed over BuildNextDatagram. Helper names
// start with Am.

import std.crypto
import std.encoding
import std.net
import std.sim
import std.time
import std.tls
import std.x509

// AmSeal seals a client Initial with packet number pn into a zeroed
// 1,200-byte datagram and returns the packet's length.
AmSeal(k: mut KeyRing, dcid: &Cid, scid: &Cid, pn: i64, out: mut []u8, now: time.Instant): int {
    for i in 0..out.Len() {
        out[i] = 0
    }
    return SealLongTest(
        k,
        Space.Initial,
        dcid,
        scid,
        pn,
        b"\x06\x00\x04test",
        out,
        now,
        time.Millis(10),
    ).Must()
}

// AmSendAll queues 8,000 bytes of Initial CRYPTO data and builds datagrams
// until none is allowed; returns the bytes built for dst.
AmSendAll(e: mut Engine, dst: &net.Addr, now: time.Instant): int {
    var big: [8000]u8 = [0x5a; 8000]
    e.crypto.Queue(e.h.Alloc(), Space.Initial, &big) else {
        Assert(false)
    }
    return AmBuildAll(e, dst, now)
}

// AmBuildAll builds datagrams until none is allowed; returns the bytes built
// for dst.
AmBuildAll(e: mut Engine, dst: &net.Addr, now: time.Instant): int {
    var out: [MaxSendDatagram]u8 = [0; MaxSendDatagram]
    var sent := 0
    for _ in 0..64 {
        built := BuildNextDatagram(e, mut out, now) else break
        Assert(AddrEqual(&built.dst, dst))
        sent += built.len
    }
    return sent
}

test "server credits the 3x send budget only for datagrams from the unvalidated peer address" (sys: &System) {
    h := sys.heap
    var clk := try sim.Sim.New(sys.arena, 91)
    defer clk.Free()
    io := clk.Io()
    now := time.Now(io)

    dcid := CidFromSlice(b"\x31\x32\x33\x34\x35\x36\x37\x38")
    cscid := CidFromSlice(b"\xc1\xc2\xc3\xc4\xc5\xc6\xc7\xc8")
    sscid := CidFromSlice(b"\x51\x52\x53\x54\x55\x56\x57\x58")
    peer := TestV4(192, 0, 2, 1, 4433)
    others: [4]net.Addr = [
        TestV4(192, 0, 2, 1, 4434),
        TestV4(192, 0, 2, 2, 4433),
        TestV4(198, 51, 100, 7, 9),
        net.Addr(
            ip: [0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 192, 0, 2, 1],
            port: 4433,
            v6: true,
        ),
    ]
    ecfg := DefaultConfig.ToEngineCfg()
    var no_cid: ?Cid = none
    var no_sk: ?&[32]u8 = none
    one := MinInitialDatagramLen
    for i in 0..others.Len() {
        var e := try Engine.New(
            h,
            io,
            true,
            &ecfg,
            &dcid,
            &dcid,
            &sscid,
            some(cscid),
            no_cid,
            peer,
            false,
            0,
            "h3",
            no_sk,
            0,
            0,
        )
        var ck := KeyRing.New(&dcid, true)
        var d: [MinInitialDatagramLen]u8 = [0; MinInitialDatagramLen]
        Assert(e.RemainingAmpBudget(&peer) == 0)

        _ = AmSeal(mut ck, &dcid, &cscid, 0, mut d, now)
        ProcessDatagram(mut e, io, mut d, peer, now)
        Assert(e.any_pkt_processed && !e.IsDead())
        Assert(e.RemainingAmpBudget(&peer) == 3 * one)

        // The same connection's DCID from another address credits nothing.
        _ = AmSeal(mut ck, &dcid, &cscid, 1, mut d, now)
        ProcessDatagram(mut e, io, mut d, others[i], now)
        Assert(e.RemainingAmpBudget(&peer) == 3 * one)

        // A datagram from the peer whose only packet fails to open still
        // counts (RFC 9000 8.1).
        n := AmSeal(mut ck, &dcid, &cscid, 2, mut d, now)
        d[n - 1] = d[n - 1] ^ 0xff
        ProcessDatagram(mut e, io, mut d, peer, now)
        Assert(!e.IsDead())
        Assert(e.RemainingAmpBudget(&peer) == 6 * one)

        sent := AmSendAll(mut e, &peer, now)
        Assert(sent > 0 && sent <= 6 * one)
        ck.Wipe()
        e.Free()
    }
}

test "endpoint connection credits its first Initial once and sends at most 3x before validation" (sys: &System) {
    a := sys.arena
    h := sys.heap
    var clk := try sim.Sim.New(a, 92)
    defer clk.Free()
    io := clk.Io()
    nc := io.NoCancel()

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

    dcid := CidFromSlice(b"\x41\x42\x43\x44\x45\x46\x47\x48")
    cscid := CidFromSlice(b"\xd1\xd2\xd3\xd4\xd5\xd6\xd7\xd8")
    peer := TestV4(127, 0, 0, 1, 44001)
    var ck := KeyRing.New(&dcid, true)
    defer ck.Wipe()
    var d: [MinInitialDatagramLen]u8 = [0; MinInitialDatagramLen]
    _ = AmSeal(mut ck, &dcid, &cscid, 0, mut d, time.Now(io))
    DispatchWithEp(&ep.core, io, &d, peer)

    var g := ep.core.Ref().st.Lock(nc).Must()
    item := g.Mut().accept_q.Pop()
    g.Unlock()
    AcceptEntry(conn: packed, ..) := item.Must()
    var qc := packed.Unpack(h)
    defer qc.MuxAbandon()

    // Drive the connection's inbox by hand, as its driver does.
    var rx: [MinInitialDatagramLen]u8 = [0; MinInitialDatagramLen]
    epr := ep.core.Ref()
    slot := epr.PopInbox(qc.ep_conn_idx, qc.ep_conn_gen).Must()
    info := epr.ReadAndFreeSlot(slot, mut rx)
    Assert(info.len == MinInitialDatagramLen && AddrEqual(&info.from, &peer))
    Assert(epr.PopInbox(qc.ep_conn_idx, qc.ep_conn_gen).IsNone())
    now := time.Now(nc)
    var ge := qc.eng.Lock(nc).Must()
    e := ge.Mut()
    ProcessDatagram(e, nc, mut rx[0..info.len], info.from, now)
    Assert(e.any_pkt_processed)
    Assert(e.RemainingAmpBudget(&peer) == 3 * MinInitialDatagramLen)
    sent := AmSendAll(e, &peer, now)
    Assert(sent > 0 && sent <= 3 * MinInitialDatagramLen)
    ge.Unlock()
}

// AmOthers returns addresses that differ from 192.0.2.1:4433 in port, host,
// network and family.
AmOthers(): [4]net.Addr {
    return [
        TestV4(192, 0, 2, 1, 4434),
        TestV4(192, 0, 2, 2, 4433),
        TestV4(198, 51, 100, 7, 9),
        net.Addr(
            ip: [0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 192, 0, 2, 1],
            port: 4433,
            v6: true,
        ),
    ]
}

// AmBlock feeds e one client Initial from peer, sends until the 3x budget
// stops it, checks that the server is amplification-blocked with no PTO
// armed, and returns the bytes sent.
AmBlock(
    e: mut Engine,
    io: Io,
    ck: mut KeyRing,
    dcid: &Cid,
    cscid: &Cid,
    peer: &net.Addr,
    now: time.Instant,
): int {
    var d: [MinInitialDatagramLen]u8 = [0; MinInitialDatagramLen]
    _ = AmSeal(ck, dcid, cscid, 0, mut d, now)
    ProcessDatagram(e, io, mut d, *peer, now)
    Assert(e.any_pkt_processed && !e.IsDead())
    sent := AmSendAll(e, peer, now)
    Assert(sent > 0 && sent <= 3 * MinInitialDatagramLen)
    Assert(e.rec.server_amp_blocked)
    Assert(e.rec.Timer(now).IsNone())
    left := e.RemainingAmpBudget(peer)
    Assert(left == 3 * MinInitialDatagramLen - sent && left < MinInitialDatagramLen)
    return sent
}

// AmFromOthers feeds e one client Initial from each of AmOthers, starting at
// packet number pn, and checks that each leaves the amplification block, the
// unarmed timer and the budget as they were and lets nothing be built.
AmFromOthers(
    e: mut Engine,
    io: Io,
    ck: mut KeyRing,
    dcid: &Cid,
    cscid: &Cid,
    peer: &net.Addr,
    pn: i64,
    now: time.Instant,
): i64 {
    others := AmOthers()
    left := e.RemainingAmpBudget(peer)
    pto_count := e.rec.PtoCount()
    var d: [MinInitialDatagramLen]u8 = [0; MinInitialDatagramLen]
    var out: [MaxSendDatagram]u8 = [0; MaxSendDatagram]
    var next := pn
    for i in 0..others.Len() {
        _ = AmSeal(ck, dcid, cscid, next, mut d, now)
        next += 1
        ProcessDatagram(e, io, mut d, others[i], now)
        Assert(!e.IsDead())
        Assert(e.rec.server_amp_blocked)
        Assert(e.rec.Timer(now).IsNone())
        Assert(e.probe_owed_count == 0 && e.rec.PtoCount() == pto_count)
        Assert(e.RemainingAmpBudget(peer) == left)
        Assert(BuildNextDatagram(e, mut out, now).IsNone())
        Assert(e.rec.server_amp_blocked)
    }
    return next
}

test "an amplification-blocked server unblocks and rearms its PTO only for a datagram from the peer address" (sys: &System) {
    var clk := try sim.Sim.New(sys.arena, 93)
    defer clk.Free()
    io := clk.Io()
    now := time.Now(io)

    dcid := CidFromSlice(b"\x61\x62\x63\x64\x65\x66\x67\x68")
    cscid := CidFromSlice(b"\xe1\xe2\xe3\xe4\xe5\xe6\xe7\xe8")
    sscid := CidFromSlice(b"\x71\x72\x73\x74\x75\x76\x77\x78")
    peer := TestV4(192, 0, 2, 1, 4433)
    ecfg := DefaultConfig.ToEngineCfg()
    var no_cid: ?Cid = none
    var no_sk: ?&[32]u8 = none
    one := MinInitialDatagramLen
    var e := try Engine.New(
        sys.heap,
        io,
        true,
        &ecfg,
        &dcid,
        &dcid,
        &sscid,
        some(cscid),
        no_cid,
        peer,
        false,
        0,
        "h3",
        no_sk,
        0,
        0,
    )
    defer e.Free()
    var ck := KeyRing.New(&dcid, true)
    defer ck.Wipe()

    sent1 := AmBlock(mut e, io, mut ck, &dcid, &cscid, &peer, now)
    pn := AmFromOthers(mut e, io, mut ck, &dcid, &cscid, &peer, 1, now)

    // A datagram from the peer, even one whose packet fails to open, lifts
    // the block, arms the PTO timer and lets the server send up to the new
    // 3x budget.
    var d: [MinInitialDatagramLen]u8 = [0; MinInitialDatagramLen]
    n := AmSeal(mut ck, &dcid, &cscid, pn, mut d, now)
    d[n - 1] = d[n - 1] ^ 0xff
    ProcessDatagram(mut e, io, mut d, peer, now)
    Assert(!e.IsDead())
    Assert(!e.rec.server_amp_blocked)
    Assert(e.rec.Timer(now).Must().Nanos() > 0)
    Assert(e.probe_owed_count == 0 && e.rec.PtoCount() == 0)
    Assert(e.RemainingAmpBudget(&peer) == 6 * one - sent1)
    sent2 := AmBuildAll(mut e, &peer, now)
    Assert(sent2 > 0 && sent1 + sent2 <= 6 * one)
    Assert(e.rec.server_amp_blocked)
    Assert(e.rec.Timer(now).IsNone())

    // Blocked again: other addresses still change nothing.
    _ = AmFromOthers(mut e, io, mut ck, &dcid, &cscid, &peer, pn + 1, now)
}

test "an amplification-blocked server past its PTO probes at once only for a datagram from the peer address" (sys: &System) {
    var clk := try sim.Sim.New(sys.arena, 94)
    defer clk.Free()
    io := clk.Io()
    t0 := time.Now(io)

    dcid := CidFromSlice(b"\x81\x82\x83\x84\x85\x86\x87\x88")
    cscid := CidFromSlice(b"\xf1\xf2\xf3\xf4\xf5\xf6\xf7\xf8")
    sscid := CidFromSlice(b"\x91\x92\x93\x94\x95\x96\x97\x98")
    peer := TestV4(192, 0, 2, 1, 4433)
    ecfg := DefaultConfig.ToEngineCfg()
    var no_cid: ?Cid = none
    var no_sk: ?&[32]u8 = none
    one := MinInitialDatagramLen
    var e := try Engine.New(
        sys.heap,
        io,
        true,
        &ecfg,
        &dcid,
        &dcid,
        &sscid,
        some(cscid),
        no_cid,
        peer,
        false,
        0,
        "h3",
        no_sk,
        0,
        0,
    )
    defer e.Free()
    var ck := KeyRing.New(&dcid, true)
    defer ck.Wipe()

    sent1 := AmBlock(mut e, io, mut ck, &dcid, &cscid, &peer, t0)

    // Half a PTO past the first PTO, other addresses still run no probe.
    pto_ns := e.rec.Pto().Nanos()
    t1 := TRecTick(mut clk, time.Nanos(pto_ns + pto_ns / 2))
    pn := AmFromOthers(mut e, io, mut ck, &dcid, &cscid, &peer, 1, t1)

    // The peer's datagram unblocks the server, runs the overdue PTO now and
    // rearms the timer with the backed-off period.
    var d: [MinInitialDatagramLen]u8 = [0; MinInitialDatagramLen]
    _ = AmSeal(mut ck, &dcid, &cscid, pn, mut d, t1)
    ProcessDatagram(mut e, io, mut d, peer, t1)
    Assert(!e.IsDead())
    Assert(!e.rec.server_amp_blocked)
    Assert(e.probe_owed_count > 0 && e.rec.PtoCount() == 1)
    rem := e.rec.Timer(t1).Must().Nanos()
    Assert(rem > 0 && rem <= pto_ns)
    Assert(e.RemainingAmpBudget(&peer) == 6 * one - sent1)
    sent2 := AmBuildAll(mut e, &peer, t1)
    Assert(sent2 > 0 && sent1 + sent2 <= 6 * one)
}
