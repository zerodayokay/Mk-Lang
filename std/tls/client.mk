// Why: an https or wss client needs a TLS 1.3 handshake written in Mk, with
// fixed bounds on memory, so std.http and std.websocket need no C library.
//
// What: tls.Client, the TLS 1.3 client handshake (ClientFlights,
// ClientFlightsWith, ClientWith, ClientHandshake), Ccs and Chosen.
//
// How: RFC 8446 section 2 full handshake with HelloRetryRequest (4.1.4),
// server certificate verification by std.x509 and CertificateVerify/Finished
// by std.crypto, D.4 compatibility mode, empty Certificate on
// CertificateRequest, and psk_dhe_ke resumption (resume.mk). Uses the shared
// handshake primitives in handshake.mk on one arena freed before Client returns.

import std.crypto
import std.net
import std.task
import std.time
import std.x509

// Ccs is the dummy ChangeCipherSpec record's content (RFC 8446 D.4).
const Ccs: [1]u8 = [1]

// Chosen is the protocol the handshake chose, copied out of its buffers.
struct Chosen {
    alpn: [255]u8
    n: int
}

// ClientFlights is the client's side of RFC 8446 2's handshake over the
// Wire w: ClientHello, a HelloRetryRequest answered once, ServerHello,
// then under the handshake keys EncryptedExtensions, an optional
// CertificateRequest, Certificate, CertificateVerify and Finished, then
// the client's Finished, and both directions on the application keys.
// alert gets the alert a failure reports. Over TCP, when c.resume is true,
// the ClientHello asks for tickets and offers c.session when it may be
// offered (resume.mk); a server that takes it sends EncryptedExtensions
// and Finished only (RFC 8446 2.2). res gets whether the handshake resumed
// and, when the client keeps tickets, what its connection keeps them with.
ClientFlights[W: Wire](
    h: &Heap,
    a: &Arena,
    io: Io,
    w: mut W,
    c: &Config,
    host: str,
    suites: []u16,
    params: []u8,
    alert: mut u8,
    no_alert: mut bool,
    res: mut Resumption,
): Error!Chosen {
    var peer := PeerInfo.New()
    return try ClientFlightsWith(
        h,
        a,
        io,
        w,
        c,
        host,
        suites,
        params,
        alert,
        no_alert,
        res,
        mut peer,
    )
}

// ClientFlightsWith is ClientFlights, also populating peer with the client's
// SNI hostname and the verified server leaf certificate subject.
ClientFlightsWith[W: Wire](
    h: &Heap,
    a: &Arena,
    io: Io,
    w: mut W,
    c: &Config,
    host: str,
    suites: []u16,
    params: []u8,
    alert: mut u8,
    no_alert: mut bool,
    res: mut Resumption,
    peer: mut PeerInfo,
): Error!Chosen {
    var hs := try Hs.New(a, false)
    onerr {
        *alert = hs.alert
        *no_alert = hs.no_alert
    }
    quic := w.Quic()
    var shares := Zero[Shares]()
    defer shares.Wipe()
    try crypto.Random(io, mut shares.x25519)
    shares.x25519_pub = crypto.X25519(&shares.x25519, &X25519Base)
    var m := Hello(sni: "", suites, alpn: c.alpn, group: GroupX25519, cookie: b"", ..zero)
    if !quic && c.min_version == Version.Tls12 {
        // The TLS 1.2 client is on (client12.mk).
        m.suites = try WithSuites12(a, suites)
    }
    try crypto.Random(io, mut m.random)
    if !quic {
        try crypto.Random(io, mut m.sid)
    }
    name := HostOf(host)
    if !IsIpLiteral(name) {
        m.sni = name
        if name.Len() <= 255 {
            peer.sni_len = name.Len()
            (mut peer.sni[0..name.Len()]).CopyFrom(name.AsBytes())
        }
    }
    // Resumption (RFC 8446 2.2, resume.mk): a client that keeps tickets asks
    // for them with psk_key_exchange_modes, and offers c.session when it is
    // for this host, alive, and of a hash one of the suites has. Never keep
    // or offer session tickets when certificate or hostname verification is
    // skipped, so an unverified session cannot later bypass full verification.
    keep := c.resume && !quic && name.Len() <= 255 && !c.insecure_skip_verify && !c.insecure_skip_hostname
    now := time.Wall(io).UnixNanos()
    var offer: ?&Session = none
    if keep {
        if s := c.session {
            if s.Offerable(name, now) && HasSuiteOf(m.suites, SuiteHash(s.suite)) {
                offer = some(s)
            }
        }
    }
    var pkind := crypto.HashKind.Sha256
    var phl := 0
    var psched := Schedule.New(pkind)
    defer psched.Wipe()
    var ticket: []u8 = b""
    var age: u32 = 0
    if s := offer {
        pkind = SuiteHash(s.suite)
        phl = HashLen(pkind)
        psched.Wipe()
        psched = Schedule.WithPsk(pkind, s.psk[0..phl])
        ticket = s.ticket[0..s.ticket_len]
        age = s.Age(now)
    }
    extra := (if quic { 4 + params.Len() } else { 0 }) + 64 + ticket.Len() + phl
    var out := try a.Slice[u8](HelloSize(&m) + extra)
    var wo := Out.New(mut out[..])
    WriteHelloPsk(mut wo, &m, &shares, quic, params, keep, ticket, age, phl)
    if wo.full {
        // The extensions past their 2-byte length: an ALPN list that fits
        // its own (ClientWith checked it) but not beside the other
        // extensions, or a host of tens of KiB.
        fail Unsupported
    }
    if phl > 0 {
        FillBinder(&hs.transcript, &psched.early, mut wo.b[0..wo.at])
    }
    hs.transcript.Add(wo.b[0..wo.at])
    try w.Send(io, wo.b[0..wo.at])
    // ServerHello, after at most one HelloRetryRequest (RFC 8446 4.1.4).
    var retried := false
    var retry_suite := Suite.Aes128Gcm
    var suite := Suite.Aes128Gcm
    var group: u16 = 0
    var key: [65]u8 = [0; 65]
    var key_len := 0
    var resumed := false
    for {
        n := try hs.Expect(w, io, HsServerHello)
        sh := try ParseServerHello(hs.buf[4..n])
        retry := sh.IsRetry()
        if !quic && !retry && !retried && Offers12(&m) && try Is12(&sh) {
            // The server chose TLS 1.2, which the client offered.
            return try w.Tls12(h, a, io, c, mut hs, &m, n, name)
        }
        if retry && retried {
            try Bad(mut hs.alert, AlertUnexpectedMessage)
        }
        r := try CheckServerHelloPsk(mut hs.alert, &sh, &m, retry, quic, phl > 0)
        if retried && r.says.suite != retry_suite {
            try Bad(mut hs.alert, AlertIllegalParameter)
        }
        kind := SuiteHash(r.says.suite)
        if r.psk && kind != pkind {
            // The PSK's hash is the suite's (RFC 8446 4.2.11).
            try Bad(mut hs.alert, AlertIllegalParameter)
        }
        hs.transcript.Choose(kind)
        if !retry {
            resumed = r.psk
            suite = r.says.suite
            group = r.says.group
            key_len = r.says.key.Len()
            if key_len > 65 {
                try Bad(mut hs.alert, AlertIllegalParameter)
            }
            (mut key[0..key_len]).CopyFrom(r.says.key)
            hs.transcript.Add(hs.buf[0..n])
            hs.Drop(n)
            break
        }
        hs.transcript.Restart(kind)
        hs.transcript.Add(hs.buf[0..n])
        if r.cookie.Len() > 0 {
            cookie := try a.Slice[u8](r.cookie.Len())
            (mut cookie[..]).CopyFrom(r.cookie)
            m.cookie = cookie[..]
        }
        retry_suite = r.says.suite
        m.group = r.says.group
        retried = true
        if phl > 0 && kind != pkind {
            // A PSK of another hash than the suite the server asks for is
            // not offered again (RFC 8446 4.1.4).
            phl = 0
        }
        hs.Drop(n)
        if hs.have != 0 {
            try Bad(mut hs.alert, AlertUnexpectedMessage)
        }
        if m.group == GroupP256 {
            sec := crypto.EcSecret.Generate(io, crypto.Curve.P256) else e {
                match e {
                    Canceled {
                        fail Canceled
                    }
                    _ {
                        try Bad(mut hs.alert, AlertInternalError)
                        fail Protocol
                    }
                }
            }
            // A P-256 secret's public point fits 65 bytes: Public cannot
            // fail.
            _ = sec.Public(mut shares.p256_pub).Must()
            shares.p256 = some(sec)
        }
        // Compatibility mode (RFC 8446 D.4): the dummy ChangeCipherSpec
        // goes before the second ClientHello.
        try w.Compat(io)
        out2 := try a.Slice[u8](HelloSize(&m) + extra)
        var w2 := Out.New(out2)
        WriteHelloPsk(mut w2, &m, &shares, quic, params, keep, ticket, age, phl)
        if w2.full {
            fail Unsupported
        }
        if phl > 0 {
            // The binder covers the restarted transcript (RFC 8446
            // 4.2.11.2).
            FillBinder(&hs.transcript, &psched.early, mut w2.b[0..w2.at])
        }
        hs.transcript.Add(w2.b[0..w2.at])
        try w.Send(io, w2.b[0..w2.at])
    }
    if hs.have != 0 {
        // A message after ServerHello in its plaintext record or Initial
        // CRYPTO stream would span the key change (RFC 8446 5.1, RFC
        // 9001 4.1.3).
        if quic {
            try BadNoAlert(mut hs.no_alert)
        } else {
            try Bad(mut hs.alert, AlertUnexpectedMessage)
        }
    }
    // The version is TLS 1.3: the server's Certificate may take its bound.
    hs.big = true
    kind := SuiteHash(suite)
    hl := HashLen(kind)
    var shared: [32]u8 = [0; 32]
    try SharedSecret(mut hs.alert, &shares, group, key[0..key_len], mut shared)
    // A resumed handshake's early secret is the PSK's (RFC 8446 7.1).
    var sched := if resumed { psched } else { Schedule.New(kind) }
    defer sched.Wipe()
    sched.DeriveHandshake(&shared)
    crypto.Wipe(mut shared)
    var th: [48]u8 = [0; 48]
    hs.transcript.Sum(kind, mut th)
    var c_hs := DeriveSecret(&sched.handshake, "c hs traffic", th[0..hl])
    defer c_hs.Wipe()
    var s_hs := DeriveSecret(&sched.handshake, "s hs traffic", th[0..hl])
    defer s_hs.Wipe()
    try w.Read(suite, &s_hs, false)
    // From here the server reads the client's records, alerts included,
    // under the client's handshake keys (RFC 8446 2); the compatibility
    // mode's dummy ChangeCipherSpec (D.4) goes first, in plaintext, unless
    // one went before a second ClientHello.
    if !retried {
        try w.Compat(io)
    }
    try w.Write(suite, &c_hs, false)
    // EncryptedExtensions (RFC 8446 4.3.1).
    var chosen := Chosen(alpn: [0; 255], n: 0)
    n1 := try hs.Expect(w, io, HsEncryptedExtensions)
    exts := try ParseEncryptedExtensions(hs.buf[4..n1])
    ee := try CheckEncryptedExtensionsWith(mut hs.alert, exts, &m, quic)
    if pp := ee.params {
        try w.Peer(pp)
    }
    (mut chosen.alpn[0..ee.alpn.Len()]).CopyFrom(ee.alpn)
    chosen.n = ee.alpn.Len()
    hs.transcript.Add(hs.buf[0..n1])
    hs.Drop(n1)
    // An optional CertificateRequest (4.3.2), then Certificate (4.4.2),
    // unless the PSK authenticates the server: a resumed handshake goes on
    // with Finished, and anything else there is unexpected_message.
    var requested := false
    var context: [255]u8 = [0; 255]
    var context_len := 0
    var cr_schemes: []u8 = b""
    var until: i64 = 0
    if s := offer {
        until = s.until
    }
    if !resumed {
        var mc := try hs.Next(w, io)
        if mc.ty == HsCertificateRequest {
            cr := try ParseCertificateRequest(hs.buf[4..mc.n])
            sig_ext := try FindExt(cr.exts, ExtSignatureAlgorithms) else {
                try Bad(mut hs.alert, AlertMissingExtension)
                b""
            }
            parsed_cr := try ParseSchemes(sig_ext)
            saved_cr := try a.Slice[u8](parsed_cr.Len())
            (mut saved_cr[..]).CopyFrom(parsed_cr)
            cr_schemes = saved_cr[..]
            context_len = cr.context.Len()
            (mut context[0..context_len]).CopyFrom(cr.context)
            requested = true
            hs.transcript.Add(hs.buf[0..mc.n])
            hs.Drop(mc.n)
            mc = try hs.Next(w, io)
        }
        if mc.ty != HsCertificate {
            try Bad(mut hs.alert, AlertUnexpectedMessage)
        }
        cert := try ParseCertificate(hs.buf[4..mc.n])
        if cert.context.Len() != 0 {
            try Bad(mut hs.alert, AlertIllegalParameter)
        }
        var chain := List[x509.Certificate].New(a)
        var entries := CertEntries.New(cert.list)
        for e := try entries.Next() {
            if e.exts.Len() != 0 {
                // No status_request or signed_certificate_timestamp was sent.
                try Bad(mut hs.alert, AlertUnsupportedExtension)
            }
            if chain.Len() == MaxChain {
                try Bad(mut hs.alert, AlertBadCertificate)
            }
            der := try a.Slice[u8](e.cert.Len())
            (mut der[..]).CopyFrom(e.cert)
            try chain.Push(try x509.Parse(a, der[..]))
        }
        if chain.Len() == 0 {
            try Bad(mut hs.alert, AlertDecodeError)
        }
        hs.transcript.Add(hs.buf[0..mc.n])
        hs.Drop(mc.n)
        certs := chain.Done()
        if !c.insecure_skip_verify {
            var pool := x509.Pool.New(certs[0..0])
            if r := c.roots {
                pool = *r
            } else {
                pool = try SystemPoolOf(h, a, io)
            }
            verify_host := if c.insecure_skip_hostname { "" } else { name }
            try x509.Verify(a, io, certs[..], &pool, time.Wall(io), verify_host)
        }
        // CertificateVerify (4.4.3) over the transcript through Certificate.
        hs.transcript.Sum(kind, mut th)
        n2 := try hs.Expect(w, io, HsCertificateVerify)
        cv := try ParseCertificateVerify(hs.buf[4..n2])
        leaf_key := certs[0].PublicKey() else {
            try Bad(mut hs.alert, AlertUnsupportedCertificate)
            fail Protocol
        }
        var content: [160]u8 = [0; 160]
        cl := SignedContent("TLS 1.3, server CertificateVerify", th[0..hl], mut content)
        try VerifySignature(mut hs.alert, &leaf_key, cv.scheme, cv.signature, content[0..cl])
        hs.transcript.Add(hs.buf[0..n2])
        hs.Drop(n2)
        until = certs[0].NotAfter().UnixNanos()
        subj := try certs[0].Subject(a)
        peer.peer_subject_len = CopySubject(mut peer.peer_subject, subj)
        peer.has_peer_cert = true
    }
    // The server's Finished (4.4.4).
    hs.transcript.Sum(kind, mut th)
    n3 := try hs.Expect(w, io, HsFinished)
    fin := try ParseFinished(hs.buf[4..n3], hl)
    var want: [48]u8 = [0; 48]
    FinishedValue(&s_hs, th[0..hl], mut want)
    if !crypto.Equal(fin, want[0..hl]) {
        try Bad(mut hs.alert, AlertDecryptError)
    }
    hs.transcript.Add(hs.buf[0..n3])
    hs.Drop(n3)
    if hs.have != 0 {
        if quic {
            try BadNoAlert(mut hs.no_alert)
        } else {
            try Bad(mut hs.alert, AlertUnexpectedMessage)
        }
    }
    // The application secrets over the transcript through the server's
    // Finished (7.1); the read side switches now.
    sched.DeriveMaster()
    hs.transcript.Sum(kind, mut th)
    var c_ap := DeriveSecret(&sched.master, "c ap traffic", th[0..hl])
    defer c_ap.Wipe()
    var s_ap := DeriveSecret(&sched.master, "s ap traffic", th[0..hl])
    defer s_ap.Wipe()
    try w.Read(suite, &s_ap, true)
    s_ap.Wipe()
    // The client's second flight under its handshake keys: optional client
    // Certificate + CertificateVerify when requested, and Finished.
    cflight := try WriteClientAuthFlight(
        a,
        io,
        mut hs.alert,
        c,
        requested,
        cr_schemes,
        context[0..context_len],
        kind,
        &c_hs,
        mut hs.transcript,
    )
    try w.Send(io, cflight)
    try w.Write(suite, &c_ap, true)
    c_ap.Wipe()
    res.resumed = resumed
    if keep {
        // The resumption master secret over the transcript through the
        // client's Finished (RFC 8446 7.1), for the tickets to come.
        hs.transcript.Sum(kind, mut th)
        res.secret = DeriveSecret(&sched.master, "res master", th[0..hl])
        res.keep = true
        res.suite = suite
        res.host_len = name.Len()
        (mut res.host[0..name.Len()]).CopyFrom(name.AsBytes())
        res.until = until
    }
    return chosen
}

/// Runs the client side of a TLS handshake over conn with the server
/// named host, and returns the TLS connection. On success the Conn holds
/// conn; on failure conn stays the caller's, mid-handshake, to Close or
/// Abandon. Two scalar multiplications and the chain's checks; allocates
/// the connection's state on h (about 72 KiB, freed by Close or Abandon)
/// and the handshake's buffers on an arena of h, freed before it returns.
///
/// It speaks TLS 1.3 (RFC 8446), or TLS 1.2 (RFC 5246, ECDHE and AEAD
/// suites) when c.min_version is Tls12 and the server chooses it; a TLS
/// 1.2 server without the extended master secret is refused with
/// Unsupported. A TLS 1.2 connection's Read fails with Protocol on a
/// HelloRequest, since there is no renegotiation. The handshake uses c's
/// roots, protocols and limits, and x509.Verify checks the server's chain
/// for host at the wall clock. A server's request for a client certificate
/// is answered with c.client_identity when set and compatible with the
/// server's advertised signature algorithms, or an empty Certificate otherwise.
///
/// With c.resume (and neither c.insecure_skip_verify nor
/// c.insecure_skip_hostname set), the client asks for session tickets,
/// which Conn.Session returns, and offers c.session when it is a TLS 1.3
/// session of host that has not expired. A server that takes it resumes
/// the session (RFC 8446 2.2, Conn.Resumed): the chain is not sent or
/// checked again, the session having been verified for host, and a fresh
/// X25519 or P-256 exchange still keys the connection. A server that does
/// not take it makes a full handshake. Resumption is disabled whenever
/// c.insecure_skip_verify or c.insecure_skip_hostname is true.
///
/// With roots none, the chain is checked against the system's pool,
/// x509.SystemPool: on Linux the whole store is read and parsed by the
/// process's first such handshake that finds a certificate, and kept on h
/// until exit. Under a simulated or taped Io, SystemRoots' pool is loaded
/// through that Io at each handshake.
///
/// Errors: the peer's Alert; Protocol and Unsupported, after the matching
/// alert was sent; Unsupported also, before any I/O, for an empty host
/// (unless c.insecure_skip_verify or c.insecure_skip_hostname is set, since
/// an empty host otherwise names nothing to check), and for a c.alpn that
/// cannot be sent (a name that is empty or over 255 bytes, or names of more
/// than 65,535 bytes in all, RFC 7301 3.1); x509.Error's members for the
/// chain; the connection's net.Error, and time.TimedOut past c.handshake;
/// OutOfMemory. A cancel leaves conn with the caller mid-handshake, with
/// an unknown part of the handshake sent: close it.
export Client(h: &Heap, io: Io, conn: net.Conn, c: &Config, host: str): Error!Conn from h, conn {
    return try ClientWith(h, io, conn, c, host, &ClientSuites)
}

// ClientWith is Client offering the cipher suites suites, in order.
ClientWith(
    h: &Heap,
    io: Io,
    conn: net.Conn,
    c: &Config,
    host: str,
    suites: []u16,
): Error!Conn from h, conn {
    if HostOf(host).Len() == 0 && !c.insecure_skip_verify && !c.insecure_skip_hostname {
        // x509.Verify checks no name for an empty host: without one any
        // certificate under the roots would do.
        fail Unsupported
    }
    if !AlpnFits(c.alpn) {
        // The configuration's protocols cannot be sent: refused before
        // any I/O, so the peer sees nothing (Go's makeClientHello too).
        fail Unsupported
    }
    var b := try Box[Halves].New(h.Alloc(), Halves.New(c.close))
    var chosen := Chosen(alpn: [0; 255], n: 0)
    var peer := PeerInfo.New()
    var resumed := false
    scope s := io.Scope() {
        s.CancelAfter(c.handshake)
        r := ClientHandshake(h, io, &conn, c, host, suites, b.Ref()) else e {
            FreeHalves(b, h)
            canceled := match e {
                Canceled { true }
                _ { false }
            }
            if task.LimitHit(&s, canceled) {
                fail time.TimedOut
            }
            fail e
        }
        chosen = r.chosen
        peer = r.peer
        resumed = r.resumed
    }
    b.Mut().alpn = chosen.alpn
    b.Mut().alpn_len = chosen.n
    b.Mut().sni = peer.sni
    b.Mut().sni_len = peer.sni_len
    b.Mut().peer_subject = peer.peer_subject
    b.Mut().peer_subject_len = peer.peer_subject_len
    b.Mut().resumed = resumed
    return Conn(conn, heap: h, box: b)
}

// ClientHandshake runs ClientFlightsWith on hv's halves, both locked for its
// whole length, on an arena of h freed when it returns; a failure sends
// the alert it chose, best effort. A client that keeps tickets leaves its
// read half what it keeps them with; resumed reports whether the
// handshake resumed a session.
ClientHandshake(
    h: &Heap,
    io: Io,
    conn: &net.Conn,
    c: &Config,
    host: str,
    suites: []u16,
    hv: &Halves,
): Error!(chosen: Chosen, peer: PeerInfo, resumed: bool) {
    var a := try Arena.New(h)
    defer a.Free()
    var gr := try hv.rd.Lock(io)
    var gw := hv.wr.Lock(io) else e {
        gr.Unlock()
        fail e
    }
    var w := RecordWire(conn, rd: gr.Mut(), wr: gw.Mut())
    var alert: u8 = 0
    var no_alert := false
    var res := Resumption.New()
    var peer := PeerInfo.New()
    chosen := ClientFlightsWith(
        h,
        &a,
        io,
        mut w,
        c,
        host,
        suites,
        b"",
        mut alert,
        mut no_alert,
        mut res,
        mut peer,
    ) else e {
        res.secret.Wipe()
        code := AlertFor(&e, alert)
        if code != 0 {
            w.Alert(io, code)
        }
        gw.Unlock()
        gr.Unlock()
        fail e
    }
    gr.Mut().Keep(&res)
    res.secret.Wipe()
    gw.Unlock()
    gr.Unlock()
    return (chosen, peer, resumed: res.resumed)
}
