// Why: server-side TLS 1.3 security invariants must fail closed on unsupported
// QUIC mTLS, wiped ticket keys, expired mTLS client certificates, malformed
// SNI hostnames, and clock-skew or negative-timestamp ticket edge cases.
//
// What: targeted test blocks covering:
// 1. QuicServer failing closed with Unsupported when client_cas or
//    require_client_cert is set.
// 2. Wiped TicketKey refusing both ticket sealing and opening of tickets
//    forged under the all-zero AES-256 key.
// 3. Short-lived mTLS client certificates resuming before NotAfter and being
//    refused after NotAfter (both on ticket issuance and resumption).
// 4. Hostile SNI bytes (NUL, CR/LF, space, non-ASCII, trailing dot, >255)
//    rejected with illegal_parameter, and unknown SNI name_type leaving
//    o.sni false.
// 5. Backward wall-clock skew clamping NewSessionTicket.lifetime to max_life
//    and negative ticket issued timestamps rejected without signed overflow.
//
// How: run by mk test --std std.tls over std.sim and unit-level wire harnesses.

import std.crypto
import std.net
import std.sim
import std.time

const ShShortClientCertPem: str = """
    -----BEGIN CERTIFICATE-----
    MIIBNjCB6aADAgECAgEOMAUGAytlcDAeMRwwGgYDVQQDExNUZXN0IENsaWVudCBS
    b290IENBMB4XDTI2MDEwMTAwMDAwMFoXDTI2MDEwMTAwMDIwMFowIjEgMB4GA1UE
    AxMXc2hvcnQtbGl2ZWQuY2xpZW50LnRlc3QwKjAFBgMrZXADIQAJaEGvvmeQRMmn
    bb09HJp0fk94VS97p4EwxqpAq70p9KNIMEYwDgYDVR0PAQH/BAQDAgeAMBMGA1Ud
    JQQMMAoGCCsGAQUFBwMCMB8GA1UdIwQYMBaAFOl80kWb8AibxNeRu4THHGckFJpX
    MAUGAytlcANBADICxN31Ts5A2LQqJgqaUCcQr5arUv9e2wX1wuLOg5QEcxi+EOn+
    4G2JYfmR/S8J9F00Tjy6wEYUg4gUrjAPWAQ=
    -----END CERTIFICATE-----
    """

const ShShortClientKeyPem: str = """
    -----BEGIN PRIVATE KEY-----
    MC4CAQAwBQYDK2VwBCIEIPRoHeIFjANOC6kdY4LtMCzyWkrA7O36KK0AYwPig58F
    -----END PRIVATE KEY-----
    """

// ShNoopQuic is a minimal QuicTransport used to verify QuicServer fails closed
// before reading or writing any CRYPTO frames when mTLS is configured.
struct ShNoopQuic {
    recv_calls: int
    send_calls: int
}

impl QuicTransport for ShNoopQuic {
    Recv(mut self, io: Io, level: QuicLevel, buf: mut []u8): Error!int {
        self.recv_calls += 1
        fail Protocol
    }

    Send(mut self, io: Io, level: QuicLevel, data: []u8): Error!void {
        self.send_calls += 1
    }

    Secret(mut self, level: QuicLevel, write: bool, suite: QuicSuite, secret: []u8): Error!void {}

    PeerParams(mut self, params: []u8): Error!void {}

    Alert(mut self, io: Io, code: u8) {}
}

// ShCaptureWire captures handshake messages sent by SendTicket / SendTicketConfig.
struct ShCaptureWire {
    buf: [1024]u8
    len: int
}

impl Wire for ShCaptureWire {
    Feed(mut self, hs: mut Hs, io: Io): Error!void {
        fail Protocol
    }

    Send(mut self, io: Io, data: []u8): Error!void {
        n := if data.Len() <= self.buf.Len() { data.Len() } else { self.buf.Len() }
        if n > 0 {
            (mut self.buf[0..n]).CopyFrom(data[0..n])
        }
        self.len = n
    }

    Compat(mut self, io: Io): Error!void {}

    Read(mut self, suite: Suite, secret: &Secret, app: bool): Error!void {}

    Write(mut self, suite: Suite, secret: &Secret, app: bool): Error!void {}

    Tls12(
        mut self,
        h: &Heap,
        a: &Arena,
        io: Io,
        c: &Config,
        hs: mut Hs,
        m: &Hello,
        n: int,
        name: str,
    ): Error!Chosen {
        fail Unsupported
    }

    Alert(mut self, io: Io, code: u8) {}

    Peer(mut self, params: []u8): Error!void {}

    Quic(&self): bool {
        return false
    }
}

// ShForgeZeroTicket seals a v2 ticket directly using raw AES-256-GCM under
// the all-zero 32-byte key (the value TicketKey.Wipe leaves behind).
ShForgeZeroTicket(sni: []u8, out: mut []u8): int {
    zero_key: [32]u8 = [0; 32]
    nonce: [12]u8 = [0x11; 12]
    var plain: [128]u8 = [0; 128]
    var w := Out.New(mut plain)
    w.U8(TicketVersionV2)
    w.U16(SuiteCode(Suite.Aes128Gcm))
    issued: i64 = 1_767_225_600_000
    w.U32(Trunc[u32](issued >> 32))
    w.U32(Trunc[u32](issued))
    w.U32(1)
    psk: [32]u8 = [0xAA; 32]
    w.Vec8(&psk)
    w.U8(1)
    peer_until: i64 = 1_800_000_000_000
    w.U32(Trunc[u32](peer_until >> 32))
    w.U32(Trunc[u32](peer_until))
    w.Vec16(b"CN=admin")
    n := w.at
    var aad: [272]u8 = [0; 272]
    aad_len := BuildTicketAadV2(sni, mut aad)
    (mut out[0..12]).CopyFrom(&nonce)
    var g := crypto.AesGcm.New(&zero_key).Must()
    m := g.Seal(&nonce, aad[0..aad_len], plain[0..n], mut out[12..12 + n + 16]).Must()
    g.Wipe()
    return 12 + m
}

// ShBuildHelloWithSniExt builds a minimal valid TLS 1.3 ClientHello carrying
// custom raw server_name extension payload sni_ext_data.
ShBuildHelloWithSniExt(a: &Arena, sni_ext_data: []u8): OutOfMemory![]u8 from a {
    buf := try a.Slice[u8](1024 + sni_ext_data.Len())
    var w := Out.New(buf)
    at := OpenMessage(mut w, HsClientHello)
    w.U16(WireTls12)
    rnd: [32]u8 = [0x33; 32]
    w.Bytes(&rnd)
    w.Vec8(b"")
    // Cipher suites: TLS_AES_128_GCM_SHA256
    cs := w.Open(2)
    w.U16(SuiteCode(Suite.Aes128Gcm))
    w.Close(cs, 2)
    // Compression methods: null
    w.U8(1)
    w.U8(0)
    // Extensions
    exts := w.Open(2)
    // supported_versions: TLS 1.3
    w.U16(ExtSupportedVersions)
    w.U16(3)
    w.U8(2)
    w.U16(WireTls13)
    // supported_groups: x25519
    w.U16(ExtSupportedGroups)
    w.U16(4)
    w.U16(2)
    w.U16(GroupX25519)
    // signature_algorithms: ed25519
    w.U16(ExtSignatureAlgorithms)
    w.U16(4)
    w.U16(2)
    w.U16(SchemeEd25519)
    // key_share: x25519
    w.U16(ExtKeyShare)
    ks := w.Open(2)
    ksl := w.Open(2)
    w.U16(GroupX25519)
    pub: [32]u8 = [0x44; 32]
    w.Vec16(&pub)
    w.Close(ksl, 2)
    w.Close(ks, 2)
    // server_name with caller-supplied raw extension data
    WriteExt(mut w, ExtServerName, sni_ext_data)
    w.Close(exts, 2)
    w.Close(at, 3)
    Assert(!w.full)
    return w.b[0..w.at]
}

// ShMakeSniList encodes one ServerName entry (name_type, name) into a
// ServerNameList payload.
ShMakeSniList(a: &Arena, name_type: u8, name: []u8): OutOfMemory![]u8 from a {
    buf := try a.Slice[u8](5 + name.Len())
    var w := Out.New(buf)
    l := w.Open(2)
    w.U8(name_type)
    w.Vec16(name)
    w.Close(l, 2)
    Assert(!w.full)
    return w.b[0..w.at]
}

test "QuicServer fails closed with Unsupported when mTLS client_cas or require_client_cert is configured" (sys: &System) {
    a := sys.arena
    h := sys.heap
    p := try SeLoadPki(a)
    std_ids: [1]Identity = [Identity(chain: p.api_chain, key: &p.api_key)]
    alpn: [1]str = ["h3"]
    params: [4]u8 = [0, 0, 0, 0]

    // Case 1: require_client_cert with client_cas set must fail closed.
    var cfg1 := DefaultConfig
    cfg1.identities = &std_ids
    cfg1.client_cas = some(&p.client_cas)
    cfg1.require_client_cert = true
    var q1 := ShNoopQuic(recv_calls: 0, send_calls: 0)
    var code1 := SeOk
    _ = QuicServer(h, sys.io, mut q1, &cfg1, &alpn, &params) else e {
        code1 = SeErrCode(&e)
        QuicDone(alpn: [0; 255], n: 0)
    }
    Assert(code1 == SeErrUnsupported && q1.recv_calls == 0 && q1.send_calls == 0)

    // Case 2: optional mTLS (client_cas set, require_client_cert false) must also fail closed.
    var cfg2 := DefaultConfig
    cfg2.identities = &std_ids
    cfg2.client_cas = some(&p.client_cas)
    var q2 := ShNoopQuic(recv_calls: 0, send_calls: 0)
    var code2 := SeOk
    _ = QuicServer(h, sys.io, mut q2, &cfg2, &alpn, &params) else e {
        code2 = SeErrCode(&e)
        QuicDone(alpn: [0; 255], n: 0)
    }
    Assert(code2 == SeErrUnsupported && q2.recv_calls == 0 && q2.send_calls == 0)
}

test "Wiped TicketKey refuses both ticket sealing and opening of all-zero forged tickets" (sys: &System) {
    a := sys.arena
    h := sys.heap
    p := try SeLoadPki(a)
    var sm := try sim.Sim.New(a, 404)
    defer sm.Free()
    io := sm.Io()
    l := try net.Listen(io, SeAddr)
    defer l.Close()

    var wiped := TicketKey.FromBytes([0x55; 32])
    wiped.Wipe()

    // Direct check: forged all-zero-key v2 ticket must not open under wiped key.
    var forged: [256]u8 = [0; 256]
    flen := ShForgeZeroTicket(b"api.example.test", mut forged)
    Assert(OpenTicketV2(&wiped, forged[0..flen], b"api.example.test", true).IsNone())

    // Live server check: server with wiped key issues no session ticket.
    std_ids: [1]Identity = [Identity(chain: p.api_chain, key: &p.api_key)]
    tkeys: [1]TicketKey = [wiped]
    var scfg := DefaultConfig
    scfg.identities = &std_ids
    scfg.ticket_keys = &tkeys

    var ccfg := DefaultConfig
    ccfg.roots = some(&p.server_roots)
    ccfg.resume = true

    r := SeRunOnce(h, io, &l, &scfg, &ccfg, "api.example.test")
    Assert(r.client.err == SeOk && r.server.err == SeOk && r.client.echoed)
    Assert(r.session.IsNone())

    // Mixed [wiped, live] skips wiped key when sealing and ignores forged zero tickets.
    var live := TicketKey.FromBytes([0x88; 32])
    defer live.Wipe()
    mixed: [2]TicketKey = [wiped, live]
    scfg.ticket_keys = &mixed
    Assert(OpenTicketAny(&scfg, forged[0..flen], b"api.example.test", true).IsNone())
    r2 := SeRunOnce(h, io, &l, &scfg, &ccfg, "api.example.test")
    Assert(r2.client.err == SeOk && r2.server.err == SeOk && r2.session.IsSome())
}

test "Expired mTLS client certificate cannot resume past its NotAfter" (sys: &System) {
    a := sys.arena
    h := sys.heap
    p := try SeLoadPki(a)
    short_chain := try SeParseChain(a, ShShortClientCertPem)
    short_key := try SeParseKey(a, ShShortClientKeyPem)

    var sm := try sim.Sim.New(a, 505)
    defer sm.Free()
    io := sm.Io()
    l := try net.Listen(io, SeAddr)
    defer l.Close()

    std_ids: [1]Identity = [Identity(chain: p.api_chain, key: &p.api_key)]
    var tk := TicketKey.FromBytes([0x66; 32])
    defer tk.Wipe()
    tkeys: [1]TicketKey = [tk]

    // Server ticket lifetime (3600s) is far longer than the client cert's 120s life.
    var scfg := DefaultConfig
    scfg.identities = &std_ids
    scfg.client_cas = some(&p.client_cas)
    scfg.require_client_cert = true
    scfg.ticket_keys = &tkeys
    scfg.ticket_lifetime = time.Seconds(3600)

    var ccfg := DefaultConfig
    ccfg.roots = some(&p.server_roots)
    ccfg.resume = true
    ccfg.client_identity = some(CertIdentity(
        chain: short_chain,
        key: SigningKey.Standard(key: &short_key),
    ))

    // t = 0s: initial full mTLS handshake succeeds and yields a session ticket.
    r0 := SeRunOnce(h, io, &l, &scfg, &ccfg, "api.example.test")
    Assert(r0.client.err == SeOk && r0.server.err == SeOk && r0.client.echoed)
    Assert(!r0.client.resumed && !r0.server.resumed)
    Assert(SeStrEq(&r0.server.subj, r0.server.subj_len, "CN=short-lived.client.test"))
    sess := r0.session else {
        Panic("expected mTLS ticket for valid short-lived client cert")
    }

    // t = 30s (< 120s NotAfter): resumption succeeds while cert is still valid.
    sm.Advance(time.Seconds(30))
    var ccfg1 := ccfg
    ccfg1.session = some(&sess)
    r1 := SeRunOnce(h, io, &l, &scfg, &ccfg1, "api.example.test")
    Assert(r1.client.err == SeOk && r1.server.err == SeOk && r1.client.echoed)
    Assert(r1.client.resumed && r1.server.resumed)
    Assert(SeStrEq(&r1.server.subj, r1.server.subj_len, "CN=short-lived.client.test"))

    // t = 130s (> 120s NotAfter): resumption MUST NOT succeed even with the
    // earlier ticket; fallback full handshake rejects the expired client cert.
    sm.Advance(time.Seconds(100))
    // Force client-side session expiry far into the future to verify the SERVER
    // itself enforces client cert NotAfter even if a client replays the ticket.
    var forced := sess
    forced.until = 2_000_000_000_000_000_000
    var ccfg2 := ccfg
    ccfg2.session = some(&forced)
    r2 := SeRunOnce(h, io, &l, &scfg, &ccfg2, "api.example.test")
    Assert(!r2.server.resumed)
    Assert(r2.server.err != SeOk)
}

// ShRejectsSni returns (rejected, alert) from ReadOfferWith on ch.
ShRejectsSni(ch: &ClientHello, scfg: &Config): (rejected: bool, alert: u8) {
    var alert: u8 = 0
    var no_alert := false
    _ = ReadOfferWith(
        mut alert,
        mut no_alert,
        ch,
        scfg,
        0,
        false,
    ) else return (rejected: true, alert)
    return (rejected: false, alert)
}

test "Hostile SNI bytes are rejected and unknown SNI name_type does not set o.sni" (sys: &System) {
    a := sys.arena
    p := try SeLoadPki(a)
    std_ids: [1]Identity = [Identity(chain: p.api_chain, key: &p.api_key)]
    var scfg := DefaultConfig
    scfg.identities = &std_ids

    // Hostile host_name values: NUL, CR/LF, space, non-ASCII, trailing dot, >255 bytes.
    bad_nul: [9]u8 = [b'a', b'p', b'i', 0, b'.', b't', b'e', b's', b't']
    bad_crlf: [10]u8 = [b'a', b'p', b'i', b'.', b't', b'e', b's', b't', 13, 10]
    bad_space: [9]u8 = [b'a', b'p', b'i', b' ', b'.', b't', b'e', b's', b't']
    bad_nonascii: [9]u8 = [b'a', b'p', b'i', b'.', 0xC3, 0xA9, b'.', b'c', b'o']
    bad_dot: [17]u8 = [
        b'a',
        b'p',
        b'i',
        b'.',
        b'e',
        b'x',
        b'a',
        b'm',
        b'p',
        b'l',
        b'e',
        b'.',
        b't',
        b'e',
        b's',
        b't',
        b'.',
    ]
    bad_long: [256]u8 = [b'a'; 256]

    bad_cases: [6][]u8 = [&bad_nul, &bad_crlf, &bad_space, &bad_nonascii, &bad_dot, &bad_long]
    for host in bad_cases {
        sni_data := try ShMakeSniList(a, 0, host)
        msg := try ShBuildHelloWithSniExt(a, sni_data)
        ch := try ParseClientHello(msg[4..])
        res := ShRejectsSni(&ch, &scfg)
        Assert(res.rejected && res.alert == AlertIllegalParameter)
    }

    // Unknown name_type = 1 must parse cleanly without setting o.sni = true.
    unk_data := try ShMakeSniList(a, 1, b"opaque-id")
    unk_msg := try ShBuildHelloWithSniExt(a, unk_data)
    unk_ch := try ParseClientHello(unk_msg[4..])
    var ualert: u8 = 0
    var uno_alert := false
    ro := try ReadOfferWith(mut ualert, mut uno_alert, &unk_ch, &scfg, 0, false)
    Assert(!ro.offer.sni && ro.offer.sni_len == 0)
}

test "Backward clock skew clamps ticket lifetime and negative issued rejects cleanly without panic" (sys: &System) {
    a := sys.arena
    var sm := try sim.Sim.New(a, 606)
    defer sm.Free()
    io := sm.Io()

    // 1. Negative st.issued in TicketPlainV2 and TicketPlain must return none (no panic).
    var neg_v2: [128]u8 = [0; 128]
    var w2 := Out.New(mut neg_v2)
    w2.U8(TicketVersionV2)
    w2.U16(SuiteCode(Suite.Aes128Gcm))
    // issued = i64::MIN (0x80000000_00000000) — subtracting from positive now would overflow!
    w2.U32(0x8000_0000)
    w2.U32(0x0000_0000)
    w2.U32(1)
    psk: [32]u8 = [0x11; 32]
    w2.Vec8(&psk)
    w2.U8(0)
    w2.U32(0)
    w2.U32(0)
    w2.Vec16(b"")
    Assert(TicketPlainV2(w2.b[0..w2.at]).IsNone())

    var neg_v1: [64]u8 = [0; 64]
    var w1 := Out.New(mut neg_v1)
    w1.U8(TicketVersion)
    w1.U16(SuiteCode(Suite.Aes128Gcm))
    w1.U32(0x8000_0000)
    w1.U32(0x0000_0000)
    w1.U32(1)
    w1.Vec8(&psk)
    Assert(TicketPlain(w1.b[0..w1.at]).IsNone())

    // 2. Backward wall-clock skew between ClientHello (issued) and SendTicketConfig:
    //    issued is 1 hour in the future relative to current wall clock -> lifetime must
    //    clamp to max_life (60s), never max_life + 3600s or > 604800s.
    var tk := TicketKey.FromBytes([0x77; 32])
    defer tk.Wipe()
    tkeys: [1]TicketKey = [tk]
    var scfg := DefaultConfig
    scfg.ticket_keys = &tkeys
    scfg.ticket_lifetime = time.Seconds(60)
    var res := Secret(kind: crypto.HashKind.Sha256, b: [0x22; 48])
    defer res.Wipe()
    var peer := PeerInfo.New()
    now_ms := time.Wall(io).UnixNanos() / 1_000_000
    skewed_issued := now_ms + 3_600_000
    var cw := ShCaptureWire(buf: [0; 1024], len: 0)
    try SendTicketConfig(
        io,
        mut cw,
        &scfg,
        Suite.Aes128Gcm,
        &res,
        skewed_issued,
        b"api.example.test",
        &peer,
    )
    Assert(cw.len > 4)
    nt := try ParseNewTicket(cw.buf[4..cw.len])
    Assert(nt.lifetime <= 60 && nt.lifetime > 0)

    // Same check on v1 SendTicket: backward skew must clamp to MaxLifetime (604800s).
    var cw1 := ShCaptureWire(buf: [0; 1024], len: 0)
    try SendTicket(io, mut cw1, &tk, Suite.Aes128Gcm, &res, skewed_issued)
    Assert(cw1.len > 4)
    nt1 := try ParseNewTicket(cw1.buf[4..cw1.len])
    Assert(nt1.lifetime <= Trunc[u32](MaxLifetime) && nt1.lifetime > 0)

    // 3. TicketLeftSecs caps mTLS ticket lifetime to client cert NotAfter and
    //    returns 0 once the client certificate has expired.
    Assert(TicketLeftSecs(now_ms, now_ms, 3600, true, now_ms + 120_000) == 120)
    Assert(TicketLeftSecs(now_ms + 120_000, now_ms, 3600, true, now_ms + 120_000) == 0)
    Assert(TicketLeftSecs(now_ms + 130_000, now_ms, 3600, true, now_ms + 120_000) == 0)
}

test "TLS 1.3 resumption neither keeps nor offers tickets when insecure_skip_verify or insecure_skip_hostname is set" (sys: &System) {
    a := sys.arena
    p := try SeLoadPki(a)
    var sm := try sim.Sim.New(a, 607)
    defer sm.Free()
    io := sm.Io()

    var tk := TicketKey.FromBytes([0x5A; 32])
    defer tk.Wipe()
    tkeys: [1]TicketKey = [tk]
    std_ids: [1]Identity = [Identity(chain: p.api_chain, key: &p.api_key)]
    var scfg := DefaultConfig
    scfg.identities = &std_ids
    scfg.ticket_keys = &tkeys

    l := try net.Listen(io, SeAddr)
    defer l.Close()

    // 1. Control: verified handshake with resume=true keeps a ticket and resumes.
    var verified_cfg := DefaultConfig
    verified_cfg.roots = some(&p.server_roots)
    verified_cfg.resume = true
    r1 := SeRunOnce(sys.heap, io, &l, &scfg, &verified_cfg, "api.example.test")
    Assert(r1.client.echoed && r1.server.echoed && !r1.client.resumed)
    var valid_sess := r1.session.Must()
    defer valid_sess.Wipe()

    verified_cfg.session = some(&valid_sess)
    r2 := SeRunOnce(sys.heap, io, &l, &scfg, &verified_cfg, "api.example.test")
    Assert(r2.client.echoed && r2.server.echoed && r2.client.resumed && r2.server.resumed)

    // 2. insecure_skip_verify=true: must neither keep a ticket nor offer valid_sess.
    var skip_v := DefaultConfig
    skip_v.resume = true
    skip_v.insecure_skip_verify = true
    r3 := SeRunOnce(sys.heap, io, &l, &scfg, &skip_v, "api.example.test")
    Assert(r3.client.echoed && r3.server.echoed && !r3.client.resumed && r3.session.IsNone())

    skip_v.session = some(&valid_sess)
    r4 := SeRunOnce(sys.heap, io, &l, &scfg, &skip_v, "api.example.test")
    Assert(r4.client.echoed && r4.server.echoed && !r4.client.resumed && !r4.server.resumed && r4.session.IsNone())

    // 3. insecure_skip_hostname=true: must neither keep a ticket nor offer valid_sess.
    var skip_h := DefaultConfig
    skip_h.roots = some(&p.server_roots)
    skip_h.resume = true
    skip_h.insecure_skip_hostname = true
    r5 := SeRunOnce(sys.heap, io, &l, &scfg, &skip_h, "api.example.test")
    Assert(r5.client.echoed && r5.server.echoed && !r5.client.resumed && r5.session.IsNone())

    skip_h.session = some(&valid_sess)
    r6 := SeRunOnce(sys.heap, io, &l, &scfg, &skip_h, "api.example.test")
    Assert(r6.client.echoed && r6.server.echoed && !r6.client.resumed && !r6.server.resumed && r6.session.IsNone())
}
