// Why: an https server in Mk needs a TLS 1.3 server handshake with fixed
// bounds on memory.
//
// What: tls.Server and tls.Acceptor, over ServerHandshake and
// ServerFlights, with Offer and ReadOffer (what the server takes of a
// ClientHello), ServerShare and Sign.
//
// How: the TLS 1.3 server handshake of RFC 8446 section 2, with the
// HelloRetryRequest of 4.1.4 when the client sent no share of a group the
// server takes; key shares X25519 (preferred) and P-256; the three AEAD
// suites in the client's order; ALPN in the server's order (RFC 7301 3.2);
// SNI read and acknowledged; a server key of P-256 (ecdsa_secp256r1_sha256)
// or Ed25519, chosen as the first identity whose scheme the client lists.
//
// With a ticket key (Config.tickets) a server sends one NewSessionTicket
// after each handshake whose client offered psk_dhe_ke, and resumes a
// ticket it sealed (2.2, 4.2.11, resume.mk): EncryptedExtensions and
// Finished, no certificate. No certificate is requested, and early data is
// never accepted: a client resuming a ticket of another server under the
// same name may still send some, which the server skips (RFC 8446 4.2.10,
// up to MaxEarlySkip bytes; Go's server refuses such a ClientHello with
// unsupported_extension instead). A ClientHello whose pre_shared_key is not
// its last extension is illegal_parameter (4.2.11), a ChangeCipherSpec
// before the first ClientHello unexpected_message (5), and a client's
// NewSessionTicket after the handshake unexpected_message (4.6.1).
//
// Bounds: the ClientHello is at most 64 KiB, read through the client's Hs;
// the server's flight is built on one arena of the caller's heap, freed
// before Server returns; nothing here recurses.

import std.core
import std.crypto
import std.net
import std.task
import std.time

// Offer is what a ClientHello offers that the server takes: the suite,
// the group and the client's share for it (none: a HelloRetryRequest
// asks for the group), the identity and scheme the server signs with,
// the protocol chosen, whether server_name was sent, the legacy session
// id to echo, and whether early data was offered.
struct Offer {
    suite: Suite
    group: u16
    key: [65]u8
    key_len: int
    retry: bool
    ident: int
    scheme: u16
    alpn: [255]u8
    alpn_len: int
    sni: bool
    sni_name: [255]u8
    sni_len: int
    sid: [32]u8
    sid_len: int
    early: bool
}

// SchemeOf is the scheme the server signs with for key, 0 when std.tls
// signs with no scheme for it: P-256 ECDSA or Ed25519.
SchemeOf(key: &crypto.PrivateKey): u16 {
    return match key {
        .Ec { SchemeEcdsaP256 }
        .Ed25519 { SchemeEd25519 }
    }
}

// ReadOffer checks a ClientHello (RFC 8446 4.1.2) and picks what the
// server answers with: TLS 1.3 in supported_versions (else
// protocol_version), the null compression alone, the first suite of the
// client's std.tls builds, the first identity whose scheme the client's
// signature_algorithms lists, the client's X25519 share, else its P-256
// share, else a group of supported_groups to ask for (4.1.4), and the
// first of c.alpn the client offers (none in common is
// no_application_protocol). pre_shared_key must be the last extension
// (illegal_parameter, RFC 8446 4.2.11), and
// early_data is noted for the server to skip (4.2.10). retry is the group
// a HelloRetryRequest asked for, 0 for the first ClientHello; the second
// must carry a share of it and no early_data (4.1.2).
ReadOffer(alert: mut u8, ch: &ClientHello, c: &Config, retry: u16): Error!Offer {
    var no_alert := false
    r := try ReadOfferWith(alert, mut no_alert, ch, c, retry, false)
    return r.offer
}

// ValidSniHost checks RFC 6066 3 host_name syntax: 1..255 ASCII printable
// non-space bytes (0x21..0x7E) without a trailing dot.
ValidSniHost(host: []u8): bool {
    if host.Len() == 0 || host.Len() > 255 {
        return false
    }
    if host[host.Len() - 1] == b'.' {
        return false
    }
    for b in host {
        if b <= 0x20 || b >= 0x7F {
            return false
        }
    }
    return true
}

// ReadOfferWith is ReadOffer, in QUIC mode when quic is true: refuses a
// non-empty legacy_session_id with Protocol and no alert (RFC 9001 8.4),
// requires quic_transport_parameters (0x39, 8.2) and ALPN (0x0178, 8.1),
// and refuses 0x39 over TCP (8.2). A server with a ticket key, over TCP,
// also reads psk_key_exchange_modes (4.2.9): dhe reports psk_dhe_ke, and
// psk is the pre_shared_key's data, for AcceptPsk.
ReadOfferWith(
    alert: mut u8,
    no_alert: mut bool,
    ch: &ClientHello,
    c: &Config,
    retry: u16,
    quic: bool,
): Error!(offer: Offer, params: ?[]u8, psk: ?[]u8, dhe: bool) from ch {
    if quic && ch.legacy_id.Len() != 0 {
        *no_alert = true
        fail Protocol
    }
    var o := Offer(suite: Suite.Aes128Gcm, ident: -1, ..zero)
    if ch.compression.Len() != 1 || ch.compression[0] != 0 {
        try Bad(alert, AlertIllegalParameter)
    }
    o.sid_len = ch.legacy_id.Len()
    (mut o.sid[0..o.sid_len]).CopyFrom(ch.legacy_id)
    var versions: []u8 = ch.exts[0..0]
    var groups: []u8 = ch.exts[0..0]
    var schemes: []u8 = ch.exts[0..0]
    var shares: ?[]u8 = none
    var alpn: ?[]u8 = none
    var peer_params: ?[]u8 = none
    var psk := false
    var psk_data: ?[]u8 = none
    var dhe := false
    tickets := HasTicketKeys(c) && !quic
    var it := ExtIter.New(ch.exts)
    for x := try it.Next() {
        if psk {
            try Bad(alert, AlertIllegalParameter)
        }
        if x.ty == ExtPreSharedKey {
            psk = true
            psk_data = some(x.data)
        } else if x.ty == ExtPskModes && tickets {
            for mode in try ParsePskModes(x.data) {
                if mode == PskDheKe {
                    dhe = true
                }
            }
        } else if x.ty == ExtEarlyData {
            if retry != 0 {
                try Bad(alert, AlertIllegalParameter)
            }
            o.early = true
        } else if x.ty == ExtSupportedVersions {
            versions = try ParseVersionsClient(x.data)
        } else if x.ty == ExtSupportedGroups {
            groups = try ParseGroups(x.data)
        } else if x.ty == ExtSignatureAlgorithms {
            schemes = try ParseSchemes(x.data)
        } else if x.ty == ExtKeyShare {
            shares = some(try ParseKeySharesClient(x.data))
        } else if x.ty == ExtAlpn {
            alpn = some(try ParseAlpn(x.data))
        } else if x.ty == ExtServerName {
            if host := try ParseServerName(x.data) {
                if !ValidSniHost(host) {
                    try Bad(alert, AlertIllegalParameter)
                }
                o.sni_len = host.Len()
                (mut o.sni_name[0..host.Len()]).CopyFrom(host)
                o.sni = true
            }
        } else if x.ty == ExtQuicParams {
            if !quic {
                try Bad(alert, AlertUnsupportedExtension)
            }
            peer_params = some(x.data)
        }
    }
    if !HasU16(versions, WireTls13) {
        *alert = AlertProtocolVersion
        fail Unsupported
    }
    var found := false
    for i in 0..ch.suites.Len() / 2 {
        if s := SuiteOf(U16At(ch.suites, i)) {
            if !found {
                o.suite = s
                found = true
            }
        }
    }
    if !found {
        *alert = AlertHandshakeFailure
        fail Unsupported
    }
    sni_str := if o.sni_len > 0 {
        str.From(o.sni_name[0..o.sni_len]) else {
            try Bad(alert, AlertDecodeError)
            ""
        }
    } else {
        ""
    }
    sel := try SelectIdentity(alert, c, sni_str, schemes)
    o.ident = sel.ident
    o.scheme = sel.scheme
    list := shares else {
        // A ClientHello with supported_groups has key_share (4.2.8).
        *alert = AlertMissingExtension
        fail Protocol
    }
    if quic && peer_params.IsNone() {
        *alert = AlertMissingExtension
        fail Protocol
    }
    var x25519: ?[]u8 = none
    var p256: ?[]u8 = none
    var ks := KeyShares(c: Cursor.New(list))
    for e := try ks.Next() {
        if e.group == GroupX25519 && HasU16(groups, GroupX25519) {
            x25519 = some(e.key)
        } else if e.group == GroupP256 && HasU16(groups, GroupP256) {
            p256 = some(e.key)
        }
    }
    if k := x25519 {
        o.group = GroupX25519
        if k.Len() != 32 {
            try Bad(alert, AlertIllegalParameter)
        }
        o.key_len = 32
        (mut o.key[0..32]).CopyFrom(k)
    } else if k := p256 {
        o.group = GroupP256
        if k.Len() != 65 {
            try Bad(alert, AlertIllegalParameter)
        }
        o.key_len = 65
        (mut o.key[..]).CopyFrom(k)
    } else if retry != 0 {
        try Bad(alert, AlertIllegalParameter)
    } else if HasU16(groups, GroupX25519) {
        o.group = GroupX25519
        o.retry = true
    } else if HasU16(groups, GroupP256) {
        o.group = GroupP256
        o.retry = true
    } else {
        *alert = AlertHandshakeFailure
        fail Unsupported
    }
    if retry != 0 && o.group != retry {
        try Bad(alert, AlertIllegalParameter)
    }
    if offered := alpn {
        if c.alpn.Len() > 0 {
            for p in c.alpn {
                for q in AlpnNames(c: Cursor.New(offered)) {
                    if o.alpn_len == 0 && p.Len() > 0 && crypto.Equal(p.AsBytes(), q) {
                        o.alpn_len = p.Len()
                        (mut o.alpn[0..p.Len()]).CopyFrom(q)
                    }
                }
            }
            if o.alpn_len == 0 {
                *alert = AlertNoApplicationProtocol
                fail Unsupported
            }
        }
    }
    if quic && o.alpn_len == 0 {
        *alert = AlertNoApplicationProtocol
        fail Unsupported
    }
    if !tickets {
        psk_data = none
    }
    return (offer: o, params: peer_params, psk: psk_data, dhe)
}

// WriteServerHelloOf writes the ServerHello, or with retry the
// HelloRetryRequest (RFC 8446 4.1.3, 4.1.4), for o: supported_versions
// and key_share (the server's share, or the group asked for), and
// pre_shared_key selecting identity psk when psk is not negative (4.2.11).
WriteServerHelloOf(w: mut Out, o: &Offer, random: []u8, share: []u8, retry: bool, psk: int) {
    at := OpenMessage(w, HsServerHello)
    w.U16(WireTls12)
    w.Bytes(random)
    w.Vec8(o.sid[0..o.sid_len])
    w.U16(SuiteCode(o.suite))
    w.U8(0)
    exts := w.Open(2)
    w.U16(ExtSupportedVersions)
    v := w.Open(2)
    w.U16(WireTls13)
    w.Close(v, 2)
    w.U16(ExtKeyShare)
    k := w.Open(2)
    if retry {
        w.U16(o.group)
    } else {
        WriteKeyShare(w, o.group, share)
    }
    w.Close(k, 2)
    if psk >= 0 {
        w.U16(ExtPreSharedKey)
        w.U16(2)
        w.U16(Trunc[u16](psk))
    }
    w.Close(exts, 2)
    w.Close(at, 3)
}

// Sign writes the CertificateVerify signature of content with key under
// scheme (RFC 8446 4.4.3): ECDSA P-256 over SHA-256, DER-encoded, or
// Ed25519 over the content; returns its length. The secret's copies are
// wiped.
Sign(alert: mut u8, key: &crypto.PrivateKey, content: []u8, out: mut []u8): Protocol!int {
    match key {
        .Ec(secret) {
            var d: [64]u8 = [0; 64]
            n := Digest(crypto.HashKind.Sha256, content, mut d)
            return crypto.EcdsaSign(secret, d[0..n], crypto.SigFormat.Der, out) else {
                try Bad(alert, AlertInternalError)
                0
            }
        }
        .Ed25519(seed) {
            var sk := crypto.Ed25519.FromSeed(seed)
            sig := crypto.Ed25519.Sign(&sk, content)
            crypto.Wipe(mut sk)
            (mut out[0..64]).CopyFrom(&sig)
            return 64
        }
    }
}

// ServerShare makes the server's share for o.group into s and pub and
// returns the public value's length.
ServerShare(io: Io, alert: mut u8, o: &Offer, s: mut Shares, pub: mut []u8): Error!int {
    if o.group == GroupX25519 {
        try crypto.Random(io, mut s.x25519)
        p := crypto.X25519(&s.x25519, &X25519Base)
        (mut pub[0..32]).CopyFrom(&p)
        return 32
    }
    sec := crypto.EcSecret.Generate(io, crypto.Curve.P256) else e {
        match e {
            Canceled {
                fail Canceled
            }
            _ {
                try Bad(alert, AlertInternalError)
                fail Protocol
            }
        }
    }
    // A P-256 secret's public point fits 65 bytes: Public cannot fail.
    _ = sec.Public(mut pub[0..65]).Must()
    s.p256 = some(sec)
    return 65
}

// ServerFlights is the server's side of RFC 8446 2's handshake over the
// Wire w: ClientHello, a HelloRetryRequest and the second ClientHello when
// needed, ServerHello, then under the server's handshake keys
// EncryptedExtensions, Certificate, CertificateVerify and Finished, then the
// client's Finished, and both directions on the application keys. A
// resumed handshake (2.2: a ticket of c.tickets taken by AcceptPsk on the
// last ClientHello) sends no Certificate or CertificateVerify, and a
// server with c.tickets sends a NewSessionTicket under its application key
// to a client that offered psk_dhe_ke (4.6.1). alert gets the alert a
// failure reports, resumed whether the handshake resumed.
ServerFlights[W: Wire](
    a: &Arena,
    io: Io,
    w: mut W,
    c: &Config,
    params: []u8,
    alert: mut u8,
    no_alert: mut bool,
    resumed: mut bool,
): Error!Chosen {
    var peer := PeerInfo.New()
    return try ServerFlightsWith(a, io, w, c, params, alert, no_alert, resumed, mut peer)
}

// ServerFlightsWith is ServerFlights, also populating peer with the client's
// SNI hostname and verified mTLS client certificate subject.
ServerFlightsWith[W: Wire](
    a: &Arena,
    io: Io,
    w: mut W,
    c: &Config,
    params: []u8,
    alert: mut u8,
    no_alert: mut bool,
    resumed: mut bool,
    peer: mut PeerInfo,
): Error!Chosen {
    quic := w.Quic()
    if (c.require_client_cert && c.client_cas.IsNone()) || (quic && (c.require_client_cert || c.client_cas.IsSome())) {
        fail Unsupported
    }
    var hs := try Hs.New(a, true)
    onerr {
        *alert = hs.alert
        *no_alert = hs.no_alert
    }
    var shares := Zero[Shares]()
    defer shares.Wipe()
    n0 := try hs.Expect(w, io, HsClientHello)
    hs.hello_due = false
    ch := try ParseClientHello(hs.buf[4..n0])
    ro := try ReadOfferWith(mut hs.alert, mut hs.no_alert, &ch, c, 0, quic)
    var o := ro.offer
    if pp := ro.params {
        try w.Peer(pp)
    }
    if o.early && !quic {
        hs.early = MaxEarlySkip
    }
    kind := SuiteHash(o.suite)
    now := time.Wall(io).UnixNanos() / 1_000_000
    // The PSK this handshake resumes (resume.mk), from the last
    // ClientHello: its binder covers the transcript before it.
    var psk := Secret(kind, b: [0; 48])
    defer psk.Wipe()
    var index := -1
    // When the session's server was authenticated: now, or the resumed
    // ticket's, which the next ticket keeps.
    var issued := now
    var dhe := ro.dhe
    if !o.retry && !quic && HasTicketKeys(c) {
        if data := ro.psk {
            if dhe {
                if got := try AcceptPskConfig(
                    mut hs.alert,
                    c,
                    data,
                    &hs.transcript,
                    kind,
                    hs.buf[0..n0],
                    o.sni_name[0..o.sni_len],
                    now,
                ) {
                    psk = got.psk
                    index = int(got.index)
                    issued = got.issued
                    peer.has_peer_cert = got.has_peer_cert
                    peer.peer_until = got.peer_until
                    peer.peer_subject = got.peer_subject
                    peer.peer_subject_len = got.peer_subject_len
                }
            }
        }
    }
    hs.transcript.Add(hs.buf[0..n0])
    hs.transcript.Choose(kind)
    hs.Drop(n0)
    var head: [256]u8 = [0; 256]
    // The compatibility mode's one ChangeCipherSpec (RFC 8446 D.4), after
    // the first ServerHello or HelloRetryRequest, when the client sent a
    // session id.
    var ccs_sent := false
    if o.retry {
        // HelloRetryRequest (4.1.4): the transcript restarts from the
        // first ClientHello's hash, and the compatibility mode's
        // ChangeCipherSpec follows it when the client sent a session id.
        if hs.have != 0 {
            try Bad(mut hs.alert, AlertUnexpectedMessage)
        }
        hs.transcript.Restart(kind)
        var hw := Out.New(mut head)
        WriteServerHelloOf(mut hw, &o, &HrrRandom, b"", true, -1)
        hs.transcript.Add(hw.b[0..hw.at])
        try w.Send(io, hw.b[0..hw.at])
        if o.sid_len > 0 {
            try w.Compat(io)
            ccs_sent = true
        }
        n1 := try hs.Expect(w, io, HsClientHello)
        ch2 := try ParseClientHello(hs.buf[4..n1])
        ro2 := try ReadOfferWith(mut hs.alert, mut hs.no_alert, &ch2, c, o.group, quic)
        o2 := ro2.offer
        if o2.suite != o.suite {
            try Bad(mut hs.alert, AlertIllegalParameter)
        }
        if pp := ro2.params {
            try w.Peer(pp)
        }
        o = o2
        dhe = ro2.dhe
        if !quic && HasTicketKeys(c) {
            if data := ro2.psk {
                if dhe {
                    if got := try AcceptPskConfig(
                        mut hs.alert,
                        c,
                        data,
                        &hs.transcript,
                        kind,
                        hs.buf[0..n1],
                        o.sni_name[0..o.sni_len],
                        now,
                    ) {
                        psk = got.psk
                        index = int(got.index)
                        issued = got.issued
                        peer.has_peer_cert = got.has_peer_cert
                        peer.peer_subject = got.peer_subject
                        peer.peer_subject_len = got.peer_subject_len
                    }
                }
            }
        }
        hs.transcript.Add(hs.buf[0..n1])
        hs.Drop(n1)
        // The early data came before the second ClientHello.
        hs.early = 0
    }
    if hs.have != 0 {
        if quic {
            try BadNoAlert(mut hs.no_alert)
        } else {
            try Bad(mut hs.alert, AlertUnexpectedMessage)
        }
    }
    peer.sni = o.sni_name
    peer.sni_len = o.sni_len
    hl := HashLen(kind)
    var pub: [65]u8 = [0; 65]
    pub_len := try ServerShare(io, mut hs.alert, &o, mut shares, mut pub)
    var shared: [32]u8 = [0; 32]
    try SharedSecret(mut hs.alert, &shares, o.group, o.key[0..o.key_len], mut shared)
    var random: [32]u8 = [0; 32]
    try crypto.Random(io, mut random)
    var sw := Out.New(mut head)
    WriteServerHelloOf(mut sw, &o, &random, pub[0..pub_len], false, index)
    hs.transcript.Add(sw.b[0..sw.at])
    try w.Send(io, sw.b[0..sw.at])
    if !ccs_sent && o.sid_len > 0 {
        try w.Compat(io)
    }
    // A resumed handshake's early secret is the PSK's (RFC 8446 7.1).
    var sched := if index >= 0 { Schedule.WithPsk(kind, psk.Bytes()) } else { Schedule.New(kind) }
    defer sched.Wipe()
    sched.DeriveHandshake(&shared)
    crypto.Wipe(mut shared)
    var th: [48]u8 = [0; 48]
    hs.transcript.Sum(kind, mut th)
    var c_hs := DeriveSecret(&sched.handshake, "c hs traffic", th[0..hl])
    defer c_hs.Wipe()
    var s_hs := DeriveSecret(&sched.handshake, "s hs traffic", th[0..hl])
    defer s_hs.Wipe()
    try w.Write(o.suite, &s_hs, false)
    try w.Read(o.suite, &c_hs, false)
    // The server's flight (4.3.1, 4.3.2, 4.4.2, 4.4.3, 4.4.4), each message added
    // to the transcript as it is written.
    ident := IdentAt(c, o.ident)
    need_client_cert := index < 0 && !quic && c.client_cas.IsSome()
    var size := 2048 + o.alpn_len + if quic { 4 + params.Len() } else { 0 }
    for x in ident.chain {
        size += 5 + x.Der().Len()
    }
    flight := try a.Slice[u8](size)
    var wo := Out.New(flight)
    var start := 0
    at := OpenMessage(mut wo, HsEncryptedExtensions)
    ee := wo.Open(2)
    if o.sni {
        WriteExt(mut wo, ExtServerName, b"")
    }
    if o.alpn_len > 0 {
        wo.U16(ExtAlpn)
        e := wo.Open(2)
        l := wo.Open(2)
        wo.Vec8(o.alpn[0..o.alpn_len])
        wo.Close(l, 2)
        wo.Close(e, 2)
    }
    if quic {
        WriteExt(mut wo, ExtQuicParams, params)
    }
    wo.Close(ee, 2)
    wo.Close(at, 3)
    if need_client_cert {
        WriteClientCertRequest(mut wo)
    }
    if index < 0 {
        ca := WriteCertificateHead(mut wo, b"")
        for x in ident.chain {
            WriteCertEntry(mut wo, x.Der(), b"")
        }
        CloseCertificate(mut wo, ca)
    }
    if wo.full {
        try Bad(mut hs.alert, AlertInternalError)
    }
    hs.transcript.Add(wo.b[start..wo.at])
    start = wo.at
    if index < 0 {
        hs.transcript.Sum(kind, mut th)
        var content: [160]u8 = [0; 160]
        cl := SignedContent("TLS 1.3, server CertificateVerify", th[0..hl], mut content)
        var sig: [MaxSigBytes]u8 = [0; MaxSigBytes]
        sl := try SignKey(io, mut hs.alert, &ident.key, o.scheme, content[0..cl], mut sig)
        cv := CertificateVerify(scheme: o.scheme, signature: sig[0..sl])
        WriteCertificateVerify(mut wo, &cv)
        hs.transcript.Add(wo.b[start..wo.at])
        start = wo.at
    }
    hs.transcript.Sum(kind, mut th)
    var mine: [48]u8 = [0; 48]
    FinishedValue(&s_hs, th[0..hl], mut mine)
    WriteFinished(mut wo, mine[0..hl])
    hs.transcript.Add(wo.b[start..wo.at])
    if wo.full {
        try Bad(mut hs.alert, AlertInternalError)
    }
    try w.Send(io, wo.b[0..wo.at])
    // The application secrets over the transcript through the server's
    // Finished (7.1); the write side switches now, the read side after
    // the client's Finished.
    sched.DeriveMaster()
    hs.transcript.Sum(kind, mut th)
    var c_ap := DeriveSecret(&sched.master, "c ap traffic", th[0..hl])
    defer c_ap.Wipe()
    var s_ap := DeriveSecret(&sched.master, "s ap traffic", th[0..hl])
    defer s_ap.Wipe()
    try w.Write(o.suite, &s_ap, true)
    s_ap.Wipe()
    if need_client_cert {
        if cas := c.client_cas {
            try ReadClientCert(a, io, w, mut hs, cas, c.require_client_cert, kind, peer)
        }
        hs.transcript.Sum(kind, mut th)
    }
    n2 := try hs.Expect(w, io, HsFinished)
    fin := try ParseFinished(hs.buf[4..n2], hl)
    var want: [48]u8 = [0; 48]
    FinishedValue(&c_hs, th[0..hl], mut want)
    if !crypto.Equal(fin, want[0..hl]) {
        try Bad(mut hs.alert, AlertDecryptError)
    }
    hs.transcript.Add(hs.buf[0..n2])
    hs.Drop(n2)
    if hs.have != 0 {
        if quic {
            try BadNoAlert(mut hs.no_alert)
        } else {
            try Bad(mut hs.alert, AlertUnexpectedMessage)
        }
    }
    try w.Read(o.suite, &c_ap, true)
    c_ap.Wipe()
    if HasTicketKeys(c) && dhe && !quic {
        // The resumption master secret over the transcript through the
        // client's Finished (RFC 8446 7.1), and the ticket it makes.
        hs.transcript.Sum(kind, mut th)
        var res := DeriveSecret(&sched.master, "res master", th[0..hl])
        SendTicketConfig(io, w, c, o.suite, &res, issued, o.sni_name[0..o.sni_len], &peer) else e {
            res.Wipe()
            fail e
        }
        res.Wipe()
    }
    *resumed = index >= 0
    var chosen := Chosen(alpn: [0; 255], n: o.alpn_len)
    (mut chosen.alpn[0..o.alpn_len]).CopyFrom(o.alpn[0..o.alpn_len])
    return chosen
}

/// Runs the server side of a TLS 1.3 handshake (RFC 8446) over conn, and
/// returns the TLS connection. On success the Conn holds conn; on failure
/// conn stays the caller's, mid-handshake, to Close or Abandon. One
/// signature and two scalar multiplications; allocates the connection's
/// state on h (about 72 KiB, freed by Close or Abandon) and the
/// handshake's buffers on an arena of h, freed before it returns.
///
/// It presents the identity selected by c.select_cert (by SNI) or the first
/// of c.identities and c.cert_identities whose key the client's signature
/// schemes allow (P-256, Ed25519, P-384 or RSA-PSS), and uses c's protocols
/// and limits. When c.client_cas is set it sends CertificateRequest and
/// verifies any presented client chain with x509.VerifyClient, rejecting an
/// empty chain with certificate_required when c.require_client_cert is true.
///
/// With c.tickets or c.ticket_keys it sends the client an AEAD-encrypted
/// session ticket (SNI-bound in the AEAD additional data) once the handshake
/// is done, when the client asked for tickets, and resumes a session whose
/// ticket opens under c.tickets or any key in c.ticket_keys (RFC 8446 2.2,
/// Conn.Resumed): no certificate or signature, a fresh X25519 or P-256
/// exchange. A session lives c.ticket_lifetime (7 days by default, clamped
/// to 7 days) from the full handshake that began it; resumed tickets keep
/// that issue time, so resuming does not extend it. A ticket it cannot open,
/// too old, for another SNI or hash, or without a client certificate when
/// c.require_client_cert is true is ignored and the handshake is a full one;
/// a binder that does not match its ticket fails with Protocol (decrypt_error).
/// It accepts no early data (0-RTT).
///
/// Errors: the peer's Alert; Protocol and Unsupported, after the matching
/// alert was sent (Unsupported: no common version, suite, group, scheme or
/// protocol); the connection's net.Error, and time.TimedOut past
/// c.handshake; OutOfMemory. A cancel leaves conn with the caller
/// mid-handshake, with an unknown part of the handshake sent: close it.
export Server(h: &Heap, io: Io, conn: net.Conn, c: &Config): Error!Conn from h, conn {
    var b := try Box[Halves].New(h.Alloc(), Halves.New(c.close))
    var chosen := Chosen(alpn: [0; 255], n: 0)
    var peer := PeerInfo.New()
    var resumed := false
    scope s := io.Scope() {
        s.CancelAfter(c.handshake)
        r := ServerHandshake(h, io, &conn, c, b.Ref()) else e {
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

// ServerHandshake runs ServerFlightsWith on hv's halves, both locked for its
// whole length, on an arena of h freed when it returns; a failure sends
// the alert it chose, best effort. resumed reports whether the handshake
// resumed a session.
ServerHandshake(
    h: &Heap,
    io: Io,
    conn: &net.Conn,
    c: &Config,
    hv: &Halves,
): Error!(chosen: Chosen, peer: PeerInfo, resumed: bool) {
    var a := try Arena.New(h)
    defer a.Free()
    var gr := try hv.rd.Lock(io)
    var gw := hv.wr.Lock(io) else e {
        gr.Unlock()
        fail e
    }
    gr.Mut().server = true
    var w := RecordWire(conn, rd: gr.Mut(), wr: gw.Mut())
    var alert: u8 = 0
    var no_alert := false
    var resumed := false
    var peer := PeerInfo.New()
    chosen := ServerFlightsWith(
        &a,
        io,
        mut w,
        c,
        b"",
        mut alert,
        mut no_alert,
        mut resumed,
        mut peer,
    ) else e {
        code := AlertFor(&e, alert)
        if code != 0 {
            w.Alert(io, code)
        }
        gw.Unlock()
        gr.Unlock()
        fail e
    }
    gw.Unlock()
    gr.Unlock()
    return (chosen, peer, resumed)
}

// AcceptAlpn is the server connector's function: tls.Server over conn,
// accepting offer's protocols in its order when offer is not empty, in a
// box reserved before the handshake and filled after it; host is unused.
// It needs no `h into conn` of its own: ConnSlot.Fill takes t with no
// clause, so filling the box stores nothing into conn. The
// connector type it is given as keeps the clause.
AcceptAlpn(
    c: &Config,
    h: &Heap,
    io: Io,
    conn: net.Conn,
    host: str,
    offer: []str,
): net.Error!(conn: net.Conn, chosen: int) from h, conn {
    slot := try net.ReserveConn[Secured](h)
    n := WithOffer(c, offer)
    t := Server(h, io, conn, &n) else e {
        slot.Free(h.Alloc())
        fail HandshakeError(&e)
    }
    chosen := OfferIndex(&t, offer)
    return (conn: net.FillBufferedConn(slot, Secured(c: t)), chosen)
}

// Accept is AcceptAlpn with c's own protocols.
Accept(c: &Config, h: &Heap, io: Io, conn: net.Conn, host: str): net.Error!net.Conn from h, conn {
    own: [0]str = []
    (conn: t, ..) := try AcceptAlpn(c, h, io, conn, host, &own)
    return t
}

/// A server connector over c, to put in http.ServerOptions.secure: each
/// connection the server accepts goes through tls.Server with c. A failed
/// handshake is net.SecureFailed(why: Handshake), and one past c.handshake
/// is time.TimedOut. Its Negotiate accepts the caller's protocols, in
/// their order, in place of c.alpn. It is a plain value that borrows c;
/// copy it freely. O(1); allocates nothing until it accepts.
export Acceptor(c: &Config): net.Secure from c {
    return net.Secure.OfAlpn[Config](
        core.TypedCall[ConnectFn].Of[Config](c, Accept),
        core.TypedCall[NegotiateFn].Of[Config](c, AcceptAlpn),
    )
}
