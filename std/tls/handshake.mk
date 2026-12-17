// Why: TLS 1.3 client, server and QUIC handshakes share message framing,
// ephemeral key shares, ClientHello/ServerHello/EncryptedExtensions checks
// and CertificateVerify signature verification under fixed memory bounds.
//
// What: Hs (the handshake message reader), Bad, BadNoAlert, Shares,
// SharedSecret, IsIpLiteral, HostOf, Hello, WriteHello, WriteHelloWith,
// WriteHelloPsk, HelloSize, ServerSays, CheckServerHello,
// CheckServerHelloWith, CheckServerHelloPsk, CheckEncryptedExtensions,
// CheckEncryptedExtensionsWith, SignedContent, Digest and VerifySignature.
//
// How: RFC 8446 message framing, X25519 and P-256 key-share agreement,
// extension validation for TCP and QUIC, and signature verification via
// std.crypto and std.hash on a caller-provided arena with no recursion.

import std.crypto
import std.hash

// MaxMessage is the longest handshake message but a Certificate.
const MaxMessage: int = 65536

// MaxCertificate is the longest Certificate message (Go's
// maxHandshakeCertificateMsg).
const MaxCertificate: int = 262144

// MaxChain is the most certificates a server's chain may hold.
const MaxChain: int = 16

// MaxEarlySkip is how many bytes of records a server skips as early data
// it did not accept (RFC 8446 4.2.10): BoringSSL's kMaxEarlyDataSkipped,
// 16,384. std.tls's tickets allow no early data, so it has no
// max_early_data_size of its own; past the bound a record is read as if no
// early data had been offered, and fails.
const MaxEarlySkip: int = 16384

// Hs is a handshake in progress: the message bytes received and not yet
// consumed (buf[0..have], grown on the arena up to the bounds), the
// transcript, the alert a failure reports, whether the peer's one
// ChangeCipherSpec was seen, whether a Certificate may take MaxCertificate
// (a client after ServerHello; never a server, which takes no Certificate:
// Go's readHandshake bounds it the same way), whether a server still waits
// for the first ClientHello (a ChangeCipherSpec before it is unexpected,
// RFC 8446 5), and how many bytes of early data records a server may
// still skip (4.2.10; 0 when none was offered).
struct Hs {
    a: &Arena
    buf: mut []u8
    have: int
    transcript: Transcript
    alert: u8
    no_alert: bool
    ccs: bool
    big: bool
    hello_due: bool
    early: int
}

// Hs.New is a handshake with an empty 16 KiB buffer on a; server says
// whether it is a server's, which waits for the first ClientHello.
Hs.New(a: &Arena, server: bool): OutOfMemory!Hs from a {
    return Hs(
        a,
        buf: try a.Slice[u8](16384),
        transcript: Transcript.New(),
        hello_due: server,
        ..zero
    )
}

// Bad sets the alert of the failure about to be reported and fails with
// Protocol.
Bad(alert: mut u8, code: u8): Protocol!void {
    *alert = code
    fail Protocol
}

// BadNoAlert marks a QUIC protocol violation reported without a TLS alert.
BadNoAlert(no_alert: mut bool): Protocol!void {
    *no_alert = true
    fail Protocol
}

// Hs.Room makes room for n more bytes, growing the buffer on the arena;
// the bounds of Next keep n within one message and one record.
Hs.Room(mut self, n: int): OutOfMemory!void {
    if self.have + n <= self.buf.Len() {
        return
    }
    var size := self.buf.Len() * 2
    if size < self.have + n {
        size = self.have + n
    }
    nb := try self.a.Slice[u8](size)
    (mut nb[0..self.have]).CopyFrom(self.buf[0..self.have])
    self.buf = nb
}

// Hs.Append adds record content to the message bytes.
Hs.Append(mut self, b: []u8): OutOfMemory!void {
    try self.Room(b.Len())
    (mut self.buf[self.have..self.have + b.Len()]).CopyFrom(b)
    self.have += b.Len()
}

// Hs.Drop consumes the first n bytes, the message just handled.
Hs.Drop(mut self, n: int) {
    rest := self.have - n
    for i in 0..rest {
        self.buf[i] = self.buf[n + i]
    }
    self.have = rest
}

// Hs.Next reads from w until buf starts with one whole handshake message
// and returns its type and length with its header; the message is
// buf[0..n].
Hs.Next[W: Wire](mut self, w: mut W, io: Io): Error!(ty: u8, n: int) {
    return try self.NextOf(w, io, -1)
}

// Hs.NextOf is Next for a message of type want (any when want is -1): a
// header of another type is refused as soon as its 4 bytes are in, so
// no byte of a message the handshake cannot take is buffered past them.
Hs.NextOf[W: Wire](mut self, w: mut W, io: Io, want: int): Error!(ty: u8, n: int) {
    for {
        if self.have >= 4 {
            len := (int(self.buf[1]) << 16) | (int(self.buf[2]) << 8) | int(self.buf[3])
            max := if self.buf[0] == HsCertificate && self.big { MaxCertificate } else { MaxMessage }
            if len > max {
                try Bad(mut self.alert, AlertDecodeError)
            }
            if want >= 0 && int(self.buf[0]) != want {
                try Bad(mut self.alert, AlertUnexpectedMessage)
            }
            if self.have >= 4 + len {
                return (ty: self.buf[0], n: 4 + len)
            }
        }
        try w.Feed(mut self, io)
    }
}

// Hs.Expect reads the next message, which must be of type ty (refused at
// its header otherwise); returns its length.
Hs.Expect[W: Wire](mut self, w: mut W, io: Io, ty: u8): Error!int {
    m := try self.NextOf(w, io, int(ty))
    return m.n
}

// Shares are the client's ephemeral key shares: an X25519 secret and
// its public value, and a P-256 secret made when a HelloRetryRequest asks
// for P-256.
struct Shares {
    x25519: [32]u8
    x25519_pub: [32]u8
    p256: ?crypto.EcSecret
    p256_pub: [65]u8
}

// Shares.Wipe clears both secrets.
Shares.Wipe(mut self) {
    crypto.Wipe(mut self.x25519)
    if s := mut self.p256 {
        s.Wipe()
    }
}

// X25519Base is the X25519 base point u = 9 (RFC 7748 4.1).
const X25519Base: [32]u8 = [
    9,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
]

// SharedSecret is the (EC)DHE shared secret of the client's share for
// group with the server's key (RFC 8446 7.4): X25519's 32 bytes, refused
// when all zero (7.4.2), or P-256's x coordinate, the key a valid
// uncompressed point (4.2.8.2). out gets 32 bytes. A bad key is
// illegal_parameter.
SharedSecret(alert: mut u8, s: &Shares, group: u16, key: []u8, out: mut []u8): Protocol!void {
    if group == GroupX25519 {
        if key.Len() != 32 {
            try Bad(alert, AlertIllegalParameter)
        }
        var peer: [32]u8 = [0; 32]
        (mut peer[..]).CopyFrom(key)
        var r := crypto.X25519(&s.x25519, &peer)
        zero: [32]u8 = [0; 32]
        if crypto.Equal(&r, &zero) {
            crypto.Wipe(mut r)
            try Bad(alert, AlertIllegalParameter)
        }
        (mut out[0..32]).CopyFrom(&r)
        crypto.Wipe(mut r)
        return
    }
    secret := s.p256 else {
        try Bad(alert, AlertIllegalParameter)
        return
    }
    crypto.EcdhShared(crypto.Curve.P256, &secret, key, mut out[0..32]) else {
        try Bad(alert, AlertIllegalParameter)
    }
}

// IsIpLiteral reports whether host is an IPv4 or IPv6 literal, which
// server_name does not carry (RFC 6066 3).
IsIpLiteral(host: str): bool {
    b := host.AsBytes()
    var dots := 0
    for x in b {
        if x == b':' {
            return true
        }
        if x == b'.' {
            dots += 1
        } else if x < b'0' || x > b'9' {
            return false
        }
    }
    return dots == 3
}

// HostOf is host without IPv6 brackets or a final dot, as it is checked
// against the certificate and sent in server_name.
HostOf(host: str): str from host {
    var h := host
    if h.Len() >= 2 && h.StartsWith("[") && h.EndsWith("]") {
        h = h[1..h.Len() - 1]
    }
    if h.Len() > 1 && h.EndsWith(".") {
        h = h[0..h.Len() - 1]
    }
    return h
}

// The schemes the client offers in signature_algorithms (RFC 8446
// 4.2.3), in preference order: the CertificateVerify schemes std.crypto
// verifies, then PKCS#1 v1.5 for certificate signatures only.
const ClientSchemes: [9]u16 = [SchemeEcdsaP256, SchemeEd25519, SchemePssSha256, SchemeEcdsaP384, SchemePssSha384,
    SchemePssSha512, SchemePkcs1Sha256, SchemePkcs1Sha384, SchemePkcs1Sha512]

// ClientSuites are the cipher suites the client offers.
const ClientSuites: [3]u16 = [0x1301, 0x1303, 0x1302]

// Hello is what a ClientHello says: the random, the session id, the host
// for server_name (empty for none), the protocols, which share to send
// and the cookie to echo.
struct Hello {
    suites: []u16
    random: [32]u8
    sid: [32]u8
    sni: str
    alpn: []str
    group: u16
    cookie: []u8
}

// WriteHello writes a ClientHello (RFC 8446 4.1.2) with the client's
// extensions (4.2): server_name, supported_groups, signature_algorithms,
// supported_versions, key_share with one share, ALPN when protocols are
// offered, and the cookie after a HelloRetryRequest.
WriteHello(w: mut Out, m: &Hello, s: &Shares) {
    WriteHelloWith(w, m, s, false, b"")
}

// WriteHelloWith is WriteHello, in QUIC mode when quic is true (RFC 9001
// 8.2, 8.4): empty legacy_session_id and quic_transport_parameters (0x39).
WriteHelloWith(w: mut Out, m: &Hello, s: &Shares, quic: bool, params: []u8) {
    WriteHelloPsk(w, m, s, quic, params, false, b"", 0, 0)
}

// WriteHelloPsk is WriteHelloWith, with psk_key_exchange_modes offering
// psk_dhe_ke when modes is true (RFC 8446 4.2.9), and, when hl is not 0, a
// pre_shared_key offering ticket with the obfuscated age age and a binder
// of hl bytes for FillBinder, as the last extension (4.2.11).
WriteHelloPsk(
    w: mut Out,
    m: &Hello,
    s: &Shares,
    quic: bool,
    params: []u8,
    modes: bool,
    ticket: []u8,
    age: u32,
    hl: int,
) {
    at := OpenMessage(w, HsClientHello)
    w.U16(WireTls12)
    w.Bytes(&m.random)
    if quic {
        w.Vec8(b"")
    } else {
        w.Vec8(&m.sid)
    }
    suites := w.Open(2)
    for x in m.suites {
        w.U16(x)
    }
    w.Close(suites, 2)
    w.U8(1)
    w.U8(0)
    exts := w.Open(2)
    if m.sni.Len() > 0 {
        w.U16(ExtServerName)
        e := w.Open(2)
        WriteServerName(w, m.sni.AsBytes())
        w.Close(e, 2)
    }
    w.U16(ExtSupportedGroups)
    e1 := w.Open(2)
    l1 := w.Open(2)
    w.U16(GroupX25519)
    w.U16(GroupP256)
    w.Close(l1, 2)
    w.Close(e1, 2)
    w.U16(ExtSignatureAlgorithms)
    e2 := w.Open(2)
    l2 := w.Open(2)
    for x in ClientSchemes {
        w.U16(x)
    }
    w.Close(l2, 2)
    w.Close(e2, 2)
    w.U16(ExtSupportedVersions)
    e3 := w.Open(2)
    l3 := w.Open(1)
    w.U16(WireTls13)
    if !quic && Offers12(m) {
        w.U16(WireTls12)
    }
    w.Close(l3, 1)
    w.Close(e3, 2)
    w.U16(ExtKeyShare)
    e4 := w.Open(2)
    l4 := w.Open(2)
    if m.group == GroupX25519 {
        WriteKeyShare(w, GroupX25519, &s.x25519_pub)
    } else {
        WriteKeyShare(w, GroupP256, &s.p256_pub)
    }
    w.Close(l4, 2)
    w.Close(e4, 2)
    if m.alpn.Len() > 0 {
        w.U16(ExtAlpn)
        e5 := w.Open(2)
        WriteAlpn(w, m.alpn)
        w.Close(e5, 2)
    }
    if m.cookie.Len() > 0 {
        w.U16(ExtCookie)
        e6 := w.Open(2)
        w.Vec16(m.cookie)
        w.Close(e6, 2)
    }
    if quic {
        WriteExt(w, ExtQuicParams, params)
    } else if Offers12(m) {
        WriteHello12Exts(w)
    }
    if modes {
        w.U16(ExtPskModes)
        w.U16(2)
        w.U8(1)
        w.U8(PskDheKe)
    }
    if hl > 0 {
        WritePsk(w, ticket, age, hl)
    }
    w.Close(exts, 2)
    w.Close(at, 3)
}

// HelloSize bounds a ClientHello's length for its buffer.
HelloSize(m: &Hello): int {
    var n := 512 + 2 * m.suites.Len() + m.sni.Len() + m.cookie.Len()
    for p in m.alpn {
        n += 1 + p.Len()
    }
    return n
}

// ServerSays is what the ServerHello's checks keep: the suite and the
// server's share.
struct ServerSays {
    suite: Suite
    group: u16
    key: []u8
}

// CheckServerHello checks a ServerHello or HelloRetryRequest against the
// ClientHello it answers (RFC 8446 4.1.3, 4.1.4, 4.2): TLS 1.3 chosen
// through supported_versions, the session id echoed, no compression, an
// offered suite, and only the extensions the message may carry; returns
// the suite and the key_share data (or the HRR's selected group, key
// empty), and the cookie when an HRR has one.
CheckServerHello(
    alert: mut u8,
    sh: &ServerHello,
    m: &Hello,
    retry: bool,
): Error!(says: ServerSays, cookie: []u8) from sh {
    return try CheckServerHelloWith(alert, sh, m, retry, false)
}

// CheckServerHelloWith is CheckServerHello, expecting an empty
// legacy_session_id_echo when quic is true (RFC 9001 8.4).
CheckServerHelloWith(
    alert: mut u8,
    sh: &ServerHello,
    m: &Hello,
    retry: bool,
    quic: bool,
): Error!(says: ServerSays, cookie: []u8) from sh {
    r := try CheckServerHelloPsk(alert, sh, m, retry, quic, false)
    return (says: r.says, cookie: r.cookie)
}

// CheckServerHelloPsk is CheckServerHelloWith for a ClientHello that
// offered one PSK when psk_offered is true: a ServerHello (not a
// HelloRetryRequest) may then carry pre_shared_key, whose selected_identity
// must be 0, the one offered (RFC 8446 4.2.11, illegal_parameter); psk
// reports that the server took it.
CheckServerHelloPsk(
    alert: mut u8,
    sh: &ServerHello,
    m: &Hello,
    retry: bool,
    quic: bool,
    psk_offered: bool,
): Error!(says: ServerSays, cookie: []u8, psk: bool) from sh {
    var it := ExtIter.New(sh.exts)
    var version: u16 = 0
    var share: ?[]u8 = none
    var cookie: []u8 = sh.exts[0..0]
    var psk := false
    for x := try it.Next() {
        if x.ty == ExtSupportedVersions {
            version = try ParseVersionServer(x.data)
        } else if x.ty == ExtKeyShare {
            share = some(x.data)
        } else if x.ty == ExtCookie && retry {
            cookie = try ParseCookie(x.data)
        } else if x.ty == ExtPreSharedKey && psk_offered && !retry {
            if try ParsePskSelected(x.data) != 0 {
                try Bad(alert, AlertIllegalParameter)
            }
            psk = true
        } else {
            try Bad(alert, AlertUnsupportedExtension)
        }
    }
    if version == 0 {
        // No supported_versions: the server chose TLS 1.2 or older.
        *alert = AlertProtocolVersion
        fail Unsupported
    }
    if version != WireTls13 || sh.version != WireTls12 || sh.compression != 0 {
        try Bad(alert, AlertIllegalParameter)
    }
    if quic {
        if sh.legacy_id.Len() != 0 {
            try Bad(alert, AlertIllegalParameter)
        }
    } else if !crypto.Equal(sh.legacy_id, &m.sid) {
        try Bad(alert, AlertIllegalParameter)
    }
    var offered := false
    for x in m.suites {
        if x == sh.suite {
            offered = true
        }
    }
    suite := SuiteOf(sh.suite) else {
        try Bad(alert, AlertIllegalParameter)
        fail Protocol
    }
    if !offered {
        try Bad(alert, AlertIllegalParameter)
    }
    data := share else {
        if retry && cookie.Len() > 0 {
            return (says: ServerSays(suite, group: m.group, key: cookie[0..0]), cookie, psk: false)
        }
        try Bad(alert, AlertMissingExtension)
        fail Protocol
    }
    if retry {
        g := try ParseKeyShareRetry(data)
        if (g != GroupX25519 && g != GroupP256) || g == m.group {
            try Bad(alert, AlertIllegalParameter)
        }
        return (says: ServerSays(suite, group: g, key: data[0..0]), cookie, psk: false)
    }
    e := try ParseKeyShareServer(data)
    if e.group != m.group {
        try Bad(alert, AlertIllegalParameter)
    }
    return (says: ServerSays(suite, group: e.group, key: e.key), cookie, psk)
}

// CheckEncryptedExtensions reads EncryptedExtensions (RFC 8446 4.3.1):
// server_name's empty acknowledgement when one was sent, supported_groups
// (informative), and ALPN, one protocol the client offered (RFC 7301
// 3.1); any other extension was not asked for (unsupported_extension, 4.2).
// Returns the chosen protocol, empty for none.
CheckEncryptedExtensions(alert: mut u8, exts: []u8, m: &Hello): Protocol![]u8 from exts {
    r := try CheckEncryptedExtensionsWith(alert, exts, m, false)
    return r.alpn
}

// CheckEncryptedExtensionsWith is CheckEncryptedExtensions, in QUIC mode
// when quic is true: requires quic_transport_parameters (0x39, RFC 9001
// 8.2) and ALPN (0x0178, RFC 9001 8.1), refusing 0x39 when !quic (8.2).
CheckEncryptedExtensionsWith(
    alert: mut u8,
    exts: []u8,
    m: &Hello,
    quic: bool,
): Protocol!(alpn: []u8, params: ?[]u8) from exts {
    var it := ExtIter.New(exts)
    var chosen: []u8 = exts[0..0]
    var params: ?[]u8 = none
    for x := try it.Next() {
        if x.ty == ExtServerName && m.sni.Len() > 0 && x.data.Len() == 0 {
            continue
        }
        if x.ty == ExtSupportedGroups {
            _ = try ParseGroups(x.data)
            continue
        }
        if x.ty == ExtQuicParams && quic {
            params = some(x.data)
            continue
        }
        if x.ty == ExtAlpn && m.alpn.Len() > 0 {
            list := try ParseAlpn(x.data)
            var names := AlpnNames(c: Cursor.New(list))
            p := names.Next() else {
                try Bad(alert, AlertDecodeError)
                fail Protocol
            }
            if names.Next().IsSome() {
                try Bad(alert, AlertIllegalParameter)
            }
            var offered := false
            for o in m.alpn {
                if crypto.Equal(o.AsBytes(), p) {
                    offered = true
                }
            }
            if !offered {
                try Bad(
                    alert,
                    if quic { AlertNoApplicationProtocol } else { AlertIllegalParameter },
                )
            }
            chosen = p
            continue
        }
        try Bad(alert, AlertUnsupportedExtension)
    }
    if quic {
        if params.IsNone() {
            try Bad(alert, AlertMissingExtension)
        }
        if chosen.Len() == 0 {
            try Bad(alert, AlertNoApplicationProtocol)
        }
    }
    return (alpn: chosen, params)
}

// SignedContent writes what a CertificateVerify signs (RFC 8446 4.4.3):
// 64 spaces, the context string, a zero byte and the transcript hash;
// returns its length.
SignedContent(context: str, hash: []u8, out: mut []u8): int {
    for i in 0..64 {
        out[i] = 0x20
    }
    (mut out[64..64 + context.Len()]).CopyFrom(context.AsBytes())
    at := 64 + context.Len()
    out[at] = 0
    (mut out[at + 1..at + 1 + hash.Len()]).CopyFrom(hash)
    return at + 1 + hash.Len()
}

// Digest writes the hash of msg under the scheme's hash h to out and
// returns its length.
Digest(h: crypto.HashKind, msg: []u8, out: mut []u8): int {
    return match h {
        .Sha256 {
            d := hash.Sha256(msg)
            (mut out[0..32]).CopyFrom(&d)
            32
        }
        .Sha384 {
            d := hash.Sha384(msg)
            (mut out[0..48]).CopyFrom(&d)
            48
        }
        .Sha512 {
            d := hash.Sha512(msg)
            (mut out[0..64]).CopyFrom(&d)
            64
        }
    }
}

// VerifySignature checks a CertificateVerify's signature over content
// with the leaf's key (RFC 8446 4.4.3): the scheme must be one the client
// offered and fit the key, its curve and its hash (ECDSA P-256 with
// SHA-256 and P-384 with SHA-384, RSA-PSS with an rsaEncryption key,
// Ed25519); a mismatch is illegal_parameter, a signature that does not
// verify decrypt_error.
VerifySignature(
    alert: mut u8,
    key: &crypto.PublicKey,
    scheme: u16,
    sig: []u8,
    content: []u8,
): Protocol!void {
    var d: [64]u8 = [0; 64]
    ok := match key {
        .Ec(curve, point) {
            if scheme == SchemeEcdsaP256 && *curve == crypto.Curve.P256 {
                n := Digest(crypto.HashKind.Sha256, content, mut d)
                crypto.EcdsaVerify(*point, *curve, d[0..n], crypto.SigFormat.Der, sig)
            } else if scheme == SchemeEcdsaP384 && *curve == crypto.Curve.P384 {
                n := Digest(crypto.HashKind.Sha384, content, mut d)
                crypto.EcdsaVerify(*point, *curve, d[0..n], crypto.SigFormat.Der, sig)
            } else {
                try Bad(alert, AlertIllegalParameter)
                false
            }
        }
        .Rsa(key: rsa) {
            if scheme != SchemePssSha256 && scheme != SchemePssSha384 && scheme != SchemePssSha512 {
                try Bad(alert, AlertIllegalParameter)
            }
            h := if scheme == SchemePssSha256 {
                crypto.HashKind.Sha256
            } else if scheme == SchemePssSha384 {
                crypto.HashKind.Sha384
            } else {
                crypto.HashKind.Sha512
            }
            n := Digest(h, content, mut d)
            crypto.RsaVerifyPss(rsa, h, d[0..n], sig)
        }
        .Ed25519(key: pk) {
            if scheme != SchemeEd25519 {
                try Bad(alert, AlertIllegalParameter)
            }
            if sig.Len() != 64 {
                try Bad(alert, AlertDecryptError)
            }
            var s: [64]u8 = [0; 64]
            (mut s[..]).CopyFrom(sig)
            crypto.Ed25519.Verify(pk, content, &s)
        }
    }
    if !ok {
        try Bad(alert, AlertDecryptError)
    }
}
