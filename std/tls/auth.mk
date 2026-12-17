// Why: multi-domain TLS 1.3 servers need SNI-based certificate selection,
// ECDSA P-384 and RSA-PSS signing, and mutual TLS (mTLS) client certificate
// verification alongside P-256 and Ed25519.
//
// What: PeerInfo, IdentCount, IdentAt, SchemeForKey, SelectIdentity, SignKey,
// WriteClientCertRequest, ReadClientCert, and WriteClientAuthFlight.
//
// How: unifies Config.identities and Config.cert_identities behind SigningKey,
// signs CertificateVerify via std.crypto's EcdsaSign, Ed25519.Sign,
// EcdsaP384Sign and RsaPssSign, and verifies mTLS chains via x509.VerifyClient
// and "TLS 1.3, client CertificateVerify" signatures.

import std.crypto
import std.time
import std.x509

// MaxSigBytes holds any CertificateVerify signature std.tls signs (up to
// 8192-bit RSA = 1024 bytes; P-384 DER is at most 104 bytes).
const MaxSigBytes: int = 1024

// MaxSubjectBytes caps the stored RFC 4514 peer certificate subject.
const MaxSubjectBytes: int = 512

// CertReqSchemes are the signature schemes a server advertises in
// CertificateRequest (RFC 8446 4.3.2), matching VerifySignature.
const CertReqSchemes: [6]u16 = [
    SchemeEcdsaP256,
    SchemeEd25519,
    SchemePssSha256,
    SchemeEcdsaP384,
    SchemePssSha384,
    SchemePssSha512,
]

// PeerInfo carries the negotiated SNI hostname and verified peer certificate
// metadata out of a handshake into Conn's Halves and resumption tickets.
struct PeerInfo {
    sni: [255]u8
    sni_len: int
    peer_subject: [MaxSubjectBytes]u8
    peer_subject_len: int
    has_peer_cert: bool
    peer_until: i64
}

PeerInfo.New(): PeerInfo {
    return Zero[PeerInfo]()
}

// CopySubject copies s into dst (at most MaxSubjectBytes), stopping on a
// UTF-8 codepoint boundary when truncated, and returns the byte count.
CopySubject(dst: mut [MaxSubjectBytes]u8, s: str): int {
    b := s.AsBytes()
    var n := b.Len()
    if n > MaxSubjectBytes {
        n = MaxSubjectBytes
        for n > 0 && (b[n] & 0xC0) == 0x80 {
            n -= 1
        }
    }
    if n > 0 {
        (mut dst[0..n]).CopyFrom(b[0..n])
    }
    return n
}

// IdentCount is the total number of server identities configured on c.
IdentCount(c: &Config): int {
    return c.identities.Len() + c.cert_identities.Len()
}

// IdentAt returns server identity idx across c.identities then c.cert_identities.
IdentAt(c: &Config, idx: int): CertIdentity from c {
    if idx < c.identities.Len() {
        id := &c.identities[idx]
        return CertIdentity(chain: id.chain, key: SigningKey.Standard(key: id.key))
    }
    return c.cert_identities[idx - c.identities.Len()]
}

// SchemeForKey selects a TLS 1.3 CertificateVerify signature scheme supported
// by both key and the peer's offered schemes list, or 0 when none matches.
SchemeForKey(key: &SigningKey, schemes: []u8): u16 {
    return match key {
        .Standard(key: k) {
            s := SchemeOf(*k)
            if s != 0 && HasU16(schemes, s) { s } else { 0 }
        }
        .EcP384 {
            if HasU16(schemes, SchemeEcdsaP384) { SchemeEcdsaP384 } else { 0 }
        }
        .Rsa {
            if HasU16(schemes, SchemePssSha256) {
                SchemePssSha256
            } else if HasU16(schemes, SchemePssSha384) {
                SchemePssSha384
            } else if HasU16(schemes, SchemePssSha512) {
                SchemePssSha512
            } else {
                0
            }
        }
    }
}

// SelectIdentity chooses the server's identity index and signature scheme for
// the client's SNI and offered signature_algorithms. When c.select_cert is
// set, returning none or an out-of-range index fails with unrecognized_name.
SelectIdentity(
    alert: mut u8,
    c: &Config,
    sni: str,
    schemes: []u8,
): Error!(ident: int, scheme: u16) {
    total := IdentCount(c)
    if sel := c.select_cert {
        idx := sel(sni) else {
            *alert = AlertUnrecognizedName
            fail Unsupported
        }
        if idx < 0 || idx >= total {
            *alert = AlertUnrecognizedName
            fail Unsupported
        }
        id := IdentAt(c, idx)
        sc := SchemeForKey(&id.key, schemes)
        if sc == 0 {
            *alert = AlertHandshakeFailure
            fail Unsupported
        }
        return (ident: idx, scheme: sc)
    }
    for i in 0..total {
        id := IdentAt(c, i)
        sc := SchemeForKey(&id.key, schemes)
        if sc != 0 {
            return (ident: i, scheme: sc)
        }
    }
    *alert = AlertHandshakeFailure
    fail Unsupported
}

// SignKey writes a TLS 1.3 CertificateVerify signature over content under key
// and scheme into out (at least MaxSigBytes bytes) and returns its length.
SignKey(
    io: Io,
    alert: mut u8,
    key: &SigningKey,
    scheme: u16,
    content: []u8,
    out: mut []u8,
): Error!int {
    return match key {
        .Standard(key: k) {
            try Sign(alert, *k, content, out)
        }
        .EcP384(secret) {
            var d: [64]u8 = [0; 64]
            n := Digest(crypto.HashKind.Sha384, content, mut d)
            crypto.EcdsaP384Sign(*secret, d[0..n], crypto.SigFormat.Der, out) else {
                try Bad(alert, AlertInternalError)
                0
            }
        }
        .Rsa(key: rk) {
            h := if scheme == SchemePssSha256 {
                crypto.HashKind.Sha256
            } else if scheme == SchemePssSha384 {
                crypto.HashKind.Sha384
            } else {
                crypto.HashKind.Sha512
            }
            var d: [64]u8 = [0; 64]
            n := Digest(h, content, mut d)
            crypto.RsaPssSign(io, *rk, h, d[0..n], out) else e {
                match e {
                    Canceled { fail Canceled }
                    _ {
                        try Bad(alert, AlertInternalError)
                        0
                    }
                }
            }
        }
    }
}

// WriteClientCertRequest writes a TLS 1.3 CertificateRequest (RFC 8446 4.3.2)
// with an empty request context and CertReqSchemes in signature_algorithms.
WriteClientCertRequest(w: mut Out) {
    at := OpenMessage(w, HsCertificateRequest)
    w.Vec8(b"")
    exts := w.Open(2)
    w.U16(ExtSignatureAlgorithms)
    e := w.Open(2)
    l := w.Open(2)
    for sc in CertReqSchemes {
        w.U16(sc)
    }
    w.Close(l, 2)
    w.Close(e, 2)
    w.Close(exts, 2)
    w.Close(at, 3)
}

// ReadClientCert reads and verifies the client's Certificate and optional
// CertificateVerify messages (RFC 8446 4.4.2, 4.4.3) against cas using
// x509.VerifyClient, adding both messages to hs.transcript.
ReadClientCert[W: Wire](
    a: &Arena,
    io: Io,
    w: mut W,
    hs: mut Hs,
    cas: &x509.Pool,
    require: bool,
    kind: crypto.HashKind,
    peer: mut PeerInfo,
): Error!void {
    hs.big = true
    nc := try hs.Expect(w, io, HsCertificate)
    cert := try ParseCertificate(hs.buf[4..nc])
    if cert.context.Len() != 0 {
        try Bad(mut hs.alert, AlertIllegalParameter)
    }
    var chain := List[x509.Certificate].New(a)
    var entries := CertEntries.New(cert.list)
    for e := try entries.Next() {
        if e.exts.Len() != 0 {
            try Bad(mut hs.alert, AlertUnsupportedExtension)
        }
        if chain.Len() == MaxChain {
            try Bad(mut hs.alert, AlertBadCertificate)
        }
        der := try a.Slice[u8](e.cert.Len())
        (mut der[..]).CopyFrom(e.cert)
        try chain.Push(try x509.Parse(a, der[..]))
    }
    hs.transcript.Add(hs.buf[0..nc])
    hs.Drop(nc)
    if chain.Len() == 0 {
        if require {
            try Bad(mut hs.alert, AlertCertificateRequired)
        }
        return
    }
    certs := chain.Done()
    try x509.VerifyClient(a, io, certs[..], cas, time.Wall(io))
    hl := HashLen(kind)
    var th: [48]u8 = [0; 48]
    hs.transcript.Sum(kind, mut th)
    nv := try hs.Expect(w, io, HsCertificateVerify)
    cv := try ParseCertificateVerify(hs.buf[4..nv])
    leaf_key := certs[0].PublicKey() else {
        try Bad(mut hs.alert, AlertUnsupportedCertificate)
        fail Protocol
    }
    var content: [160]u8 = [0; 160]
    cl := SignedContent("TLS 1.3, client CertificateVerify", th[0..hl], mut content)
    try VerifySignature(mut hs.alert, &leaf_key, cv.scheme, cv.signature, content[0..cl])
    hs.transcript.Add(hs.buf[0..nv])
    hs.Drop(nv)
    subj := try certs[0].Subject(a)
    peer.peer_subject_len = CopySubject(mut peer.peer_subject, subj)
    var min_until_ns := certs[0].NotAfter().UnixNanos()
    for i in 1..certs.Len() {
        u := certs[i].NotAfter().UnixNanos()
        if u < min_until_ns {
            min_until_ns = u
        }
    }
    peer.peer_until = if min_until_ns > 0 { min_until_ns / 1_000_000 } else { 0 }
    peer.has_peer_cert = true
}

// WriteClientAuthFlight builds the client's second handshake flight in a
// (optional Certificate and CertificateVerify when requested, plus Finished)
// and updates transcript through the client's Finished.
WriteClientAuthFlight(
    a: &Arena,
    io: Io,
    alert: mut u8,
    c: &Config,
    requested: bool,
    cr_schemes: []u8,
    context: []u8,
    kind: crypto.HashKind,
    c_hs: &Secret,
    transcript: mut Transcript,
): Error![]u8 from a {
    hl := HashLen(kind)
    var scheme: u16 = 0
    var use_cert := false
    var size := 512 + context.Len()
    if requested {
        if cid := &c.client_identity {
            if cid.chain.Len() > 0 {
                sc := SchemeForKey(&cid.key, cr_schemes)
                if sc != 0 {
                    scheme = sc
                    use_cert = true
                    size += MaxSigBytes + 64
                    for x in cid.chain {
                        size += 5 + x.Der().Len()
                    }
                }
            }
        }
    }
    buf := try a.Slice[u8](size)
    var fw := Out.New(buf)
    var start := 0
    var th: [48]u8 = [0; 48]
    if requested {
        if use_cert {
            if cid := &c.client_identity {
                at := WriteCertificateHead(mut fw, context)
                for x in cid.chain {
                    WriteCertEntry(mut fw, x.Der(), b"")
                }
                CloseCertificate(mut fw, at)
                if fw.full {
                    try Bad(alert, AlertInternalError)
                }
                transcript.Add(fw.b[start..fw.at])
                start = fw.at
                transcript.Sum(kind, mut th)
                var content: [160]u8 = [0; 160]
                cl := SignedContent("TLS 1.3, client CertificateVerify", th[0..hl], mut content)
                var sig: [MaxSigBytes]u8 = [0; MaxSigBytes]
                sl := try SignKey(io, alert, &cid.key, scheme, content[0..cl], mut sig)
                cv := CertificateVerify(scheme, signature: sig[0..sl])
                WriteCertificateVerify(mut fw, &cv)
                if fw.full {
                    try Bad(alert, AlertInternalError)
                }
                transcript.Add(fw.b[start..fw.at])
                start = fw.at
            }
        } else {
            at := WriteCertificateHead(mut fw, context)
            CloseCertificate(mut fw, at)
            if fw.full {
                try Bad(alert, AlertInternalError)
            }
            transcript.Add(fw.b[start..fw.at])
            start = fw.at
        }
    }
    transcript.Sum(kind, mut th)
    var mine: [48]u8 = [0; 48]
    FinishedValue(c_hs, th[0..hl], mut mine)
    WriteFinished(mut fw, mine[0..hl])
    if fw.full {
        try Bad(alert, AlertInternalError)
    }
    transcript.Add(fw.b[start..fw.at])
    return fw.b[0..fw.at]
}
