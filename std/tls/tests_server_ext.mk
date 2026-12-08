// Why: production TLS 1.3 servers need SNI-based certificate selection,
// ECDSA P-384 and RSA-PSS CertificateVerify signing, rotating/expiring
// SNI-bound session resumption tickets, and mutual TLS (mTLS) client
// certificate verification.
//
// What: end-to-end deterministic test blocks over std.sim exercising:
// 1. Config.select_cert across Ed25519, P-256, P-384 and RSA-PSS identities,
//    plus unrecognized_name rejection and Conn.ServerName / PeerCertSubject.
// 2. ECDSA P-384 (0x0503) and RSA-PSS (0x0804) server signing and client
//    CertificateVerify validation.
// 3. TicketKey.FromBytes, Config.ticket_keys key rotation, custom
//    Config.ticket_lifetime expiry, and SNI AAD binding on v2 tickets.
// 4. mTLS with Config.client_cas, Config.require_client_cert and
//    Config.client_identity: valid clientAuth, missing cert (required and
//    optional), untrusted CA, wrong EKU, misconfigured server, and mTLS
//    session resumption preserving PeerCertSubject.
//
// How: run by mk test --std std.tls using deterministic long-lived test
// certificates (2000-2200) over std.sim's simulated loopback and clock.

import std.crypto
import std.encoding
import std.net
import std.sim
import std.time
import std.x509

const SeAddr: str = "127.0.0.1:8443"

const SeRootPem: str = """
    -----BEGIN CERTIFICATE-----
    MIIBLjCB4aADAgECAgEBMAUGAytlcDAeMRwwGgYDVQQDExNUZXN0IFNlcnZlciBS
    b290IENBMCAXDTAwMDEwMTAwMDAwMFoYDzIyMDAwMTAxMDAwMDAwWjAeMRwwGgYD
    VQQDExNUZXN0IFNlcnZlciBSb290IENBMCowBQYDK2VwAyEAdZ5RZjHwm1j/DkXf
    7EkDQfHwM/0a90rmFJPX/aJNyu2jQjBAMA4GA1UdDwEB/wQEAwIBBjAPBgNVHRMB
    Af8EBTADAQH/MB0GA1UdDgQWBBSWydXDi70ZJXJRB+t1uhj7DXkTPzAFBgMrZXAD
    QQBoUpw2dQfUY73vrUhopjjg67s27i8NfhDNR8ccvy4erJwV8hOY8/8siKp6RcDN
    m35M4C0fOGKiBy8l3b88sBsO
    -----END CERTIFICATE-----
    """

const SeApiCertPem: str = """
    -----BEGIN CERTIFICATE-----
    MIIBTzCCAQGgAwIBAgIBAjAFBgMrZXAwHjEcMBoGA1UEAxMTVGVzdCBTZXJ2ZXIg
    Um9vdCBDQTAgFw0wMDAxMDEwMDAwMDBaGA8yMjAwMDEwMTAwMDAwMFowGzEZMBcG
    A1UEAxMQYXBpLmV4YW1wbGUudGVzdDAqMAUGAytlcAMhAFUemrweqHVwzEZkfI2T
    5OJdBvaojeUJV/mIkueS2hGwo2UwYzAOBgNVHQ8BAf8EBAMCB4AwEwYDVR0lBAww
    CgYIKwYBBQUHAwEwHwYDVR0jBBgwFoAUlsnVw4u9GSVyUQfrdboY+w15Ez8wGwYD
    VR0RBBQwEoIQYXBpLmV4YW1wbGUudGVzdDAFBgMrZXADQQAGsxYCMBnBAXGDv1sJ
    PSiI077E59QPBvZz4/oySsBM5HJMzfFawi64mmVhrqtaG1/Gp6p/BjH1UA3EuLA9
    CqcO
    -----END CERTIFICATE-----
    """

const SeApiKeyPem: str = """
    -----BEGIN PRIVATE KEY-----
    MC4CAQAwBQYDK2VwBCIEIO9UDLCiHBsp1joYHPL6YAcUeHYvzQUzQAmd3zllA8Dx
    -----END PRIVATE KEY-----
    """

const SeWwwCertPem: str = """
    -----BEGIN CERTIFICATE-----
    MIIBfjCCATCgAwIBAgIBAzAFBgMrZXAwHjEcMBoGA1UEAxMTVGVzdCBTZXJ2ZXIg
    Um9vdCBDQTAgFw0wMDAxMDEwMDAwMDBaGA8yMjAwMDEwMTAwMDAwMFowGzEZMBcG
    A1UEAxMQd3d3LmV4YW1wbGUudGVzdDBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IA
    BE0mx4nPK1Iy+RA+voMWJcS8gvsbo4p5gtT592LrXMt7oaXmMGdwCK2fS9t2AV4N
    OS3KIrghDUkDcZhQbvrlTFSjZTBjMA4GA1UdDwEB/wQEAwIHgDATBgNVHSUEDDAK
    BggrBgEFBQcDATAfBgNVHSMEGDAWgBSWydXDi70ZJXJRB+t1uhj7DXkTPzAbBgNV
    HREEFDASghB3d3cuZXhhbXBsZS50ZXN0MAUGAytlcANBAKRR592/e2ty6mothWOd
    X5daRCiOJZGdTRswnfDjlKF6KTCuZW7DOg9tyWltkPd1DphPCsVPCxTmCIiS5NCG
    gwA=
    -----END CERTIFICATE-----
    """

const SeWwwKeyPem: str = """
    -----BEGIN PRIVATE KEY-----
    MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgAULbGq617Ijh+lLY
    PFLwpRHxv2ixkJ1xdVAQ/tkf75OhRANCAARNJseJzytSMvkQPr6DFiXEvIL7G6OK
    eYLU+fdi61zLe6Gl5jBncAitn0vbdgFeDTktyiK4IQ1JA3GYUG765UxU
    -----END PRIVATE KEY-----
    """

const SeP384CertPem: str = """
    -----BEGIN CERTIFICATE-----
    MIIBnTCCAU+gAwIBAgIBBDAFBgMrZXAwHjEcMBoGA1UEAxMTVGVzdCBTZXJ2ZXIg
    Um9vdCBDQTAgFw0wMDAxMDEwMDAwMDBaGA8yMjAwMDEwMTAwMDAwMFowHDEaMBgG
    A1UEAxMRcDM4NC5leGFtcGxlLnRlc3QwdjAQBgcqhkjOPQIBBgUrgQQAIgNiAATS
    Dqb6S59BEkzVxK7nC3vSbTXjCIWCSS/RW3RQ1P9wbncwvF4/mycWLb0SqwF/wNQt
    7tW+vxyIs8t3VzR2t0eCVvUSY4QpDtUm8eNVr+oxfSruA/V5RsbvmttJWIjhp2ij
    ZjBkMA4GA1UdDwEB/wQEAwIHgDATBgNVHSUEDDAKBggrBgEFBQcDATAfBgNVHSME
    GDAWgBSWydXDi70ZJXJRB+t1uhj7DXkTPzAcBgNVHREEFTATghFwMzg0LmV4YW1w
    bGUudGVzdDAFBgMrZXADQQBS7yBcxHG2hdmIzwsf9GAnIwqEGds/jBsonRIjMoW8
    xXyx0Dpi2t6RKwM4kIee8phabHDQb7H8TcuxRvgUNE0P
    -----END CERTIFICATE-----
    """

const SeP384SecretHex: str = "664833b25c0dbf1e275deeab1fe12f2789fdc955bb18f95b1b6705899907816252b1e704971a1f7684b47f659fda741c"

const SeRsaCertPem: str = """
    -----BEGIN CERTIFICATE-----
    MIICSTCCAfugAwIBAgIBBTAFBgMrZXAwHjEcMBoGA1UEAxMTVGVzdCBTZXJ2ZXIg
    Um9vdCBDQTAgFw0wMDAxMDEwMDAwMDBaGA8yMjAwMDEwMTAwMDAwMFowGzEZMBcG
    A1UEAxMQcnNhLmV4YW1wbGUudGVzdDCCASIwDQYJKoZIhvcNAQEBBQADggEPADCC
    AQoCggEBALLLhJ9OctAA3f2AJ13XNzeMCn6BinCV/qdCG2YJByu2zbNn1D5ZwYzW
    x2cdAH3KmvfYVPVfojYRnLuUT9Ph2rpzQ70EAAkrI7ZcTu3ffFy2PPUUOpu7Mckk
    WuTTSh5MlDEfYFcuFdGPXUru8SdcxmfgTjj92D0GkjBncTZhUKHmmgsMRW2cz0om
    LJlX057SriNQfZLsMX9zB2oTx12nAFMsyL06RPb/ztrPOSaJ3od9oUreM4C0X/+2
    hRW9m3smQK2we19GpIT9e3447yHtzwAGYxNMfTx3K4XBKJSGKOPGpn78lV63Ok3s
    V/qikBjwwK9dwsDwg1RIFGHisSKLpwECAwEAAaNlMGMwDgYDVR0PAQH/BAQDAgeA
    MBMGA1UdJQQMMAoGCCsGAQUFBwMBMB8GA1UdIwQYMBaAFJbJ1cOLvRklclEH63W6
    GPsNeRM/MBsGA1UdEQQUMBKCEHJzYS5leGFtcGxlLnRlc3QwBQYDK2VwA0EAZHIN
    eVJVvoAep9w7yYGmI1yDE9p3igwKIdwrRCDZi77Asj4G3/d9FOMaxCkpYk7dSIY4
    jQxOXfKbcpNwrf9jAA==
    -----END CERTIFICATE-----
    """

const SeRsaModHex: str = "b2cb849f4e72d000ddfd80275dd737378c0a7e818a7095fea7421b6609072bb6cdb367d43e59c18cd6c7671d007dca9af7d854f55fa236119cbb944fd3e1daba7343bd0400092b23b65c4eeddf7c5cb63cf5143a9bbb31c9245ae4d34a1e4c94311f60572e15d18f5d4aeef1275cc667e04e38fdd83d0692306771366150a1e69a0b0c456d9ccf4a262c9957d39ed2ae23507d92ec317f73076a13c75da700532cc8bd3a44f6ffcedacf392689de877da14ade3380b45fffb68515bd9b7b2640adb07b5f46a484fd7b7e38ef21edcf000663134c7d3c772b85c128948628e3c6a67efc955eb73a4dec57faa29018f0c0af5dc2c0f08354481461e2b1228ba701"
const SeRsaExp: u64 = 65537
const SeRsaPrivHex: str = "42fa98e130fb33cecf5a92f2ac65de4a91ccb09d88a62a9aae3fc691cfd9fed74971e6f88caf0521e4a7e889e5d039e119edd1cde6189756bbb74d952613dae3b4207123997bd5cc5819767c0817c7878188721e8e8e6ed5222866c67c62a35f7493837cc547e92c62cf9a797ebc739b205d4d5e52ee7192bc4d540d0221b9b44ff9c4cd9f214e5a59637998e9e4cb6ca156ab752e3eb4ecb4fe29d261c3dfed225409e535a07935aac46656b7b4fb703a1cc02550c86dc8fc91fbb8bbf3af84d169ab756fc3ae53ef2ed24a6ab758838271286dbd59a2c61df630f136fd0224eb8523df6bb41a11277bf6faa882c16f242303a2f7cde65cd287da4447ce095d"

const SeClientCaPem: str = """
    -----BEGIN CERTIFICATE-----
    MIIBLjCB4aADAgECAgEKMAUGAytlcDAeMRwwGgYDVQQDExNUZXN0IENsaWVudCBS
    b290IENBMCAXDTAwMDEwMTAwMDAwMFoYDzIyMDAwMTAxMDAwMDAwWjAeMRwwGgYD
    VQQDExNUZXN0IENsaWVudCBSb290IENBMCowBQYDK2VwAyEAIats4l71lD57Lj+8
    iOK7m5srAJnraebUj1TJha06EAejQjBAMA4GA1UdDwEB/wQEAwIBBjAPBgNVHRMB
    Af8EBTADAQH/MB0GA1UdDgQWBBTpfNJFm/AIm8TXkbuExxxnJBSaVzAFBgMrZXAD
    QQAtg50KanxsjjYd5yp6CLudSAPfb+eqYhrKoqi++eXDYQ5si+x2OyMslpr4REmM
    t1V08Uoy75UdcuARoD2+X9QI
    -----END CERTIFICATE-----
    """

const SeClientCertPem: str = """
    -----BEGIN CERTIFICATE-----
    MIIBNjCB6aADAgECAgELMAUGAytlcDAeMRwwGgYDVQQDExNUZXN0IENsaWVudCBS
    b290IENBMCAXDTAwMDEwMTAwMDAwMFoYDzIyMDAwMTAxMDAwMDAwWjAgMR4wHAYD
    VQQDExVkZXZpY2UtNDIuY2xpZW50LnRlc3QwKjAFBgMrZXADIQCNLqKmJgf6gIKi
    gCtkyfls0KISVroXW3KJy5JPKj5iI6NIMEYwDgYDVR0PAQH/BAQDAgeAMBMGA1Ud
    JQQMMAoGCCsGAQUFBwMCMB8GA1UdIwQYMBaAFOl80kWb8AibxNeRu4THHGckFJpX
    MAUGAytlcANBADIXC2ucLsHh0iHcyYP0XfgXrCbIqodRLiS4vjUcSUe+8waD5Hft
    AhlAywAp8N3UuXCNm1O2C298JU5K/fuwpAY=
    -----END CERTIFICATE-----
    """

const SeClientKeyPem: str = """
    -----BEGIN PRIVATE KEY-----
    MC4CAQAwBQYDK2VwBCIEILJAt8Np8zOm5u1hjl08xlgOkyj7Q0LGihGCou26kMVm
    -----END PRIVATE KEY-----
    """

const SeWrongEkuCertPem: str = """
    -----BEGIN CERTIFICATE-----
    MIIBNjCB6aADAgECAgEMMAUGAytlcDAeMRwwGgYDVQQDExNUZXN0IENsaWVudCBS
    b290IENBMCAXDTAwMDEwMTAwMDAwMFoYDzIyMDAwMTAxMDAwMDAwWjAgMR4wHAYD
    VQQDExV3cm9uZy1la3UuY2xpZW50LnRlc3QwKjAFBgMrZXADIQCwYtB8IJ9NiENY
    jl6ZsnzH1ZgxbA38D1jbCzKTzYtx26NIMEYwDgYDVR0PAQH/BAQDAgeAMBMGA1Ud
    JQQMMAoGCCsGAQUFBwMBMB8GA1UdIwQYMBaAFOl80kWb8AibxNeRu4THHGckFJpX
    MAUGAytlcANBABREXnBwUnjv1m8Tlh6zjwudn4fLFyF/feGi2Ih2YT6M7kUhwjgm
    XtwC7RCgAfmlqHLvakNDABpt/Er6UuTaCA0=
    -----END CERTIFICATE-----
    """

const SeWrongEkuKeyPem: str = """
    -----BEGIN PRIVATE KEY-----
    MC4CAQAwBQYDK2VwBCIEIJWgKEGBVHzT1xO+6eOfe6YDgpH5aSLCX4yGssbgTCzR
    -----END PRIVATE KEY-----
    """

const SeUntrustedCertPem: str = """
    -----BEGIN CERTIFICATE-----
    MIIBMjCB5aADAgECAgENMAUGAytlcDAeMRwwGgYDVQQDExNUZXN0IFNlcnZlciBS
    b290IENBMCAXDTAwMDEwMTAwMDAwMFoYDzIyMDAwMTAxMDAwMDAwWjAcMRowGAYD
    VQQDExFyb2d1ZS5jbGllbnQudGVzdDAqMAUGAytlcAMhAB+5YoLQTt7g6bqLG1Q2
    xKEaQDcrxJdblm6ENc5YPzfGo0gwRjAOBgNVHQ8BAf8EBAMCB4AwEwYDVR0lBAww
    CgYIKwYBBQUHAwIwHwYDVR0jBBgwFoAUlsnVw4u9GSVyUQfrdboY+w15Ez8wBQYD
    K2VwA0EAMQBzmk0aHz/ITJV9aUn2gyPirQPKIEknB8CZN0OVnZy87mL2wY0n+fKo
    LUcOHsW8KGBna4S4HO1cI980QbJ5AA==
    -----END CERTIFICATE-----
    """

const SeUntrustedKeyPem: str = """
    -----BEGIN PRIVATE KEY-----
    MC4CAQAwBQYDK2VwBCIEINB+gJmDMWmOyRsEop7Je07ZY0Wq5WNOfnWf4jZlnm6a
    -----END PRIVATE KEY-----
    """

// SePki holds all parsed server and client identities and CA pools for the
// extension tests.
struct SePki {
    server_roots: x509.Pool
    client_cas: x509.Pool
    api_chain: []x509.Certificate
    api_key: crypto.PrivateKey
    www_chain: []x509.Certificate
    www_key: crypto.PrivateKey
    p384_chain: []x509.Certificate
    p384_key: crypto.EcP384Secret
    rsa_chain: []x509.Certificate
    rsa_key: crypto.RsaPrivate
    client_chain: []x509.Certificate
    client_key: crypto.PrivateKey
    wrong_eku_chain: []x509.Certificate
    wrong_eku_key: crypto.PrivateKey
    untrusted_chain: []x509.Certificate
    untrusted_key: crypto.PrivateKey
}

SeParseChain(a: &Arena, pem: str): x509.Error|OutOfMemory![]x509.Certificate from a {
    list := try x509.ParsePem(a, pem)
    done := list.Done()
    return done[..]
}

SeParseKey(a: &Arena, pem: str): encoding.Error|crypto.Error|OutOfMemory!crypto.PrivateKey {
    blocks := try encoding.ParsePem(a, pem)
    return try crypto.ParsePrivateKey(blocks[0].der)
}

SeLoadPki(a: &Arena): x509.Error|encoding.Error|crypto.Error|OutOfMemory!SePki from a {
    sroots := try SeParseChain(a, SeRootPem)
    croots := try SeParseChain(a, SeClientCaPem)
    p384_raw := try encoding.HexDecode(a, SeP384SecretHex)
    p384_key := try crypto.EcP384Secret.FromBytes(p384_raw)
    rsa_mod := try encoding.HexDecode(a, SeRsaModHex)
    rsa_priv := try encoding.HexDecode(a, SeRsaPrivHex)
    rsa_key := try crypto.RsaPrivate.New(rsa_mod, SeRsaExp, rsa_priv)
    return SePki(
        server_roots: x509.Pool.New(sroots),
        client_cas: x509.Pool.New(croots),
        api_chain: try SeParseChain(a, SeApiCertPem),
        api_key: try SeParseKey(a, SeApiKeyPem),
        www_chain: try SeParseChain(a, SeWwwCertPem),
        www_key: try SeParseKey(a, SeWwwKeyPem),
        p384_chain: try SeParseChain(a, SeP384CertPem),
        p384_key: p384_key,
        rsa_chain: try SeParseChain(a, SeRsaCertPem),
        rsa_key: rsa_key,
        client_chain: try SeParseChain(a, SeClientCertPem),
        client_key: try SeParseKey(a, SeClientKeyPem),
        wrong_eku_chain: try SeParseChain(a, SeWrongEkuCertPem),
        wrong_eku_key: try SeParseKey(a, SeWrongEkuKeyPem),
        untrusted_chain: try SeParseChain(a, SeUntrustedCertPem),
        untrusted_key: try SeParseKey(a, SeUntrustedKeyPem),
    )
}

// SeErrKind classifies a TLS error into a small integer code for assertions.
const SeOk: int = 0
const SeErrProtocol: int = 1
const SeErrUnsupported: int = 2
const SeErrUnknownCa: int = 3
const SeErrBadUsage: int = 4
const SeErrOther: int = 5
const SeErrAlertBase: int = 1000

SeErrCode(e: &Error): int {
    return match *e {
        Alert(code) { SeErrAlertBase + int(code) }
        Protocol { SeErrProtocol }
        Unsupported { SeErrUnsupported }
        x509.UnknownAuthority { SeErrUnknownCa }
        x509.BadUsage { SeErrBadUsage }
        _ { SeErrOther }
    }
}

struct SeEnd {
    err: int
    resumed: bool
    echoed: bool
    sni: [255]u8
    sni_len: int
    subj: [MaxSubjectBytes]u8
    subj_len: int
}

SeEnd.New(): SeEnd {
    return SeEnd(err: SeOk, resumed: false, echoed: false, sni: [0; 255], sni_len: 0, subj: [0; MaxSubjectBytes], subj_len: 0)
}

SeCopyStr(dst: mut []u8, s: str): int {
    b := s.AsBytes()
    n := if b.Len() < dst.Len() { b.Len() } else { dst.Len() }
    if n > 0 {
        (mut dst[0..n]).CopyFrom(b[0..n])
    }
    return n
}

SeStrEq(buf: []u8, n: int, want: str): bool {
    got := str.From(buf[0..n]) else {
        return false
    }
    return got == want
}

// SeServeOne accepts one TLS connection on l, records connection metadata,
// echoes 4 bytes, and closes cleanly.
SeServeOne(h: &Heap, io: Io, l: &net.Listener, cfg: &Config, out: mut SeEnd) {
    st := l.Accept(io) else {
        out.err = SeErrOther
        return
    }
    conn := st.Conn()
    c := Server(h, io, conn, cfg) else e {
        conn.Abandon()
        out.err = SeErrCode(&e)
        return
    }
    out.resumed = c.Resumed()
    out.sni_len = SeCopyStr(mut out.sni, c.ServerName())
    out.subj_len = SeCopyStr(mut out.subj, c.PeerCertSubject())
    var buf: [4]u8 = [0; 4]
    var got := 0
    for got < 4 {
        k := c.Read(io, mut buf[got..]) else {
            break
        }
        if k == 0 {
            break
        }
        got += k
    }
    if got == 4 {
        c.WriteAll(io, &buf) else {
            got = 0
        }
    }
    out.echoed = got == 4
    c.Close(io) else {
        c.Abandon()
    }
}

struct SeRound {
    client: SeEnd
    server: SeEnd
    session: ?Session
}

// SeClientOne dials SeAddr, runs the client handshake and 4-byte echo, and
// returns any received resumption ticket.
SeClientOne(h: &Heap, io: Io, ccfg: &Config, host: str, cli: mut SeEnd): ?Session {
    st := net.Dial(io, SeAddr) else {
        cli.err = SeErrOther
        return none
    }
    conn := st.Conn()
    c := Client(h, io, conn, ccfg, host) else e {
        conn.Abandon()
        cli.err = SeErrCode(&e)
        return none
    }
    cli.resumed = c.Resumed()
    cli.sni_len = SeCopyStr(mut cli.sni, c.ServerName())
    cli.subj_len = SeCopyStr(mut cli.subj, c.PeerCertSubject())
    c.WriteAll(io, b"ping") else e {
        cli.err = SeErrCode(&e)
        c.Abandon()
        return none
    }
    var buf: [4]u8 = [0; 4]
    var got := 0
    for got < 4 {
        k := c.Read(io, mut buf[got..]) else e {
            cli.err = SeErrCode(&e)
            break
        }
        if k == 0 {
            break
        }
        got += k
    }
    if got == 4 && SeStrEq(&buf, 4, "ping") {
        cli.echoed = true
    }
    var sess: ?Session = none
    if ccfg.resume {
        sess = c.Session(io) else { none }
    }
    c.Close(io) else {
        c.Abandon()
    }
    return sess
}

// SeRunOnce runs one client/server TLS exchange on an already-bound listener l
// under io, returning both endpoints' outcomes and any received ticket.
SeRunOnce(h: &Heap, io: Io, l: &net.Listener, scfg: &Config, ccfg: &Config, host: str): SeRound {
    var srv := SeEnd.New()
    var cli := SeEnd.New()
    var sess: ?Session = none
    scope s := io.Scope() {
        s.go SeServeOne(h, io, l, scfg, mut srv)
        sess = SeClientOne(h, io, ccfg, host, mut cli)
    }
    return SeRound(client: cli, server: srv, session: sess)
}

// SeSelectHost routes four test hostnames across identities (0..1) and
// cert_identities (2..3), returning none for any unknown SNI.
SeSelectHost(sni: str): ?int {
    if sni == "api.example.test" {
        return some(0)
    }
    if sni == "www.example.test" {
        return some(1)
    }
    if sni == "p384.example.test" {
        return some(2)
    }
    if sni == "rsa.example.test" {
        return some(3)
    }
    return none
}

test "SNI select_cert routes Ed25519, P-256, P-384 and RSA-PSS identities and rejects unknown SNI" (sys: &System) {
    a := sys.arena
    h := sys.heap
    p := try SeLoadPki(a)
    var sm := try sim.Sim.New(a, 101)
    defer sm.Free()
    io := sm.Io()
    l := try net.Listen(io, SeAddr)
    defer l.Close()

    std_ids: [2]Identity = [
        Identity(chain: p.api_chain, key: &p.api_key),
        Identity(chain: p.www_chain, key: &p.www_key),
    ]
    ext_ids: [2]CertIdentity = [
        CertIdentity(chain: p.p384_chain, key: SigningKey.EcP384(secret: &p.p384_key)),
        CertIdentity(chain: p.rsa_chain, key: SigningKey.Rsa(key: &p.rsa_key)),
    ]
    var scfg := DefaultConfig
    scfg.identities = &std_ids
    scfg.cert_identities = &ext_ids
    scfg.select_cert = some(SeSelectHost)

    var ccfg := DefaultConfig
    ccfg.roots = some(&p.server_roots)

    // 1. Ed25519 via identities[0]
    r0 := SeRunOnce(h, io, &l, &scfg, &ccfg, "api.example.test")
    Assert(r0.client.err == SeOk && r0.server.err == SeOk && r0.client.echoed && r0.server.echoed)
    Assert(SeStrEq(&r0.server.sni, r0.server.sni_len, "api.example.test"))
    Assert(SeStrEq(&r0.client.sni, r0.client.sni_len, "api.example.test"))
    Assert(SeStrEq(&r0.client.subj, r0.client.subj_len, "CN=api.example.test"))
    Assert(r0.server.subj_len == 0)

    // 2. P-256 via identities[1]
    r1 := SeRunOnce(h, io, &l, &scfg, &ccfg, "www.example.test")
    Assert(r1.client.err == SeOk && r1.server.err == SeOk && r1.client.echoed && r1.server.echoed)
    Assert(SeStrEq(&r1.server.sni, r1.server.sni_len, "www.example.test"))
    Assert(SeStrEq(&r1.client.subj, r1.client.subj_len, "CN=www.example.test"))

    // 3. ECDSA P-384 (ecdsa_secp384r1_sha384, 0x0503) via cert_identities[0]
    r2 := SeRunOnce(h, io, &l, &scfg, &ccfg, "p384.example.test")
    Assert(r2.client.err == SeOk && r2.server.err == SeOk && r2.client.echoed && r2.server.echoed)
    Assert(SeStrEq(&r2.server.sni, r2.server.sni_len, "p384.example.test"))
    Assert(SeStrEq(&r2.client.subj, r2.client.subj_len, "CN=p384.example.test"))

    // 4. RSA-PSS (rsa_pss_rsae_sha256, 0x0804) via cert_identities[1]
    r3 := SeRunOnce(h, io, &l, &scfg, &ccfg, "rsa.example.test")
    Assert(r3.client.err == SeOk && r3.server.err == SeOk && r3.client.echoed && r3.server.echoed)
    Assert(SeStrEq(&r3.server.sni, r3.server.sni_len, "rsa.example.test"))
    Assert(SeStrEq(&r3.client.subj, r3.client.subj_len, "CN=rsa.example.test"))

    // 5. Unknown SNI fails with unrecognized_name alert (112).
    r4 := SeRunOnce(h, io, &l, &scfg, &ccfg, "unknown.example.test")
    Assert(r4.server.err == SeErrUnsupported)
    Assert(r4.client.err == SeErrAlertBase + int(AlertUnrecognizedName))
}

test "TLS 1.3 session tickets support FromBytes, key rotation, custom lifetime expiry and SNI AAD binding" (sys: &System) {
    a := sys.arena
    h := sys.heap
    p := try SeLoadPki(a)
    var sm := try sim.Sim.New(a, 202)
    defer sm.Free()
    io := sm.Io()
    l := try net.Listen(io, SeAddr)
    defer l.Close()

    std_ids: [1]Identity = [Identity(chain: p.api_chain, key: &p.api_key)]
    raw1: [32]u8 = [0x41; 32]
    raw2: [32]u8 = [0x7B; 32]
    var k1 := TicketKey.FromBytes(raw1)
    defer k1.Wipe()
    var k2 := TicketKey.FromBytes(raw2)
    defer k2.Wipe()

    // Verify SNI AAD binding directly on format-2 tickets.
    var secret := Secret(kind: crypto.HashKind.Sha256, b: [0x22; 48])
    defer secret.Wipe()
    nonce: [12]u8 = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12]
    st := TicketStateV2(
        suite: Suite.Aes128Gcm,
        issued: 1_767_225_600_000,
        age_add: 7,
        psk: secret,
        has_peer_cert: false,
        peer_until: 0,
        peer_subject: [0; MaxSubjectBytes],
        peer_subject_len: 0,
    )
    var tbuf: [TicketV2SealedMax]u8 = [0; TicketV2SealedMax]
    tlen := SealTicketV2(&k1, &nonce, &st, b"api.example.test", mut tbuf)
    Assert(tlen > 0)
    // Right SNI opens cleanly; mismatched SNI is rejected by AEAD AAD check.
    opened := OpenTicketV2(&k1, tbuf[0..tlen], b"api.example.test", false)
    Assert(opened.IsSome())
    wrong_sni := OpenTicketV2(&k1, tbuf[0..tlen], b"www.example.test", false)
    Assert(wrong_sni.IsNone())

    // Phase 1: Issue ticket under [k1] with 60-second custom lifetime.
    keys1: [1]TicketKey = [k1]
    var scfg := DefaultConfig
    scfg.identities = &std_ids
    scfg.ticket_keys = &keys1
    scfg.ticket_lifetime = time.Seconds(60)

    var ccfg := DefaultConfig
    ccfg.roots = some(&p.server_roots)
    ccfg.resume = true

    r1 := SeRunOnce(h, io, &l, &scfg, &ccfg, "api.example.test")
    Assert(r1.client.err == SeOk && r1.server.err == SeOk && r1.client.echoed)
    Assert(!r1.client.resumed && !r1.server.resumed)
    s1 := r1.session else {
        Panic("expected initial session ticket")
    }

    // Phase 2: Rotate to [k2, k1] — old ticket sealed under k1 resumes and
    // server seals a new ticket under k2.
    keys2: [2]TicketKey = [k2, k1]
    scfg.ticket_keys = &keys2
    ccfg.session = some(&s1)
    r2 := SeRunOnce(h, io, &l, &scfg, &ccfg, "api.example.test")
    Assert(r2.client.err == SeOk && r2.server.err == SeOk && r2.client.echoed)
    Assert(r2.client.resumed && r2.server.resumed)
    Assert(SeStrEq(&r2.server.sni, r2.server.sni_len, "api.example.test"))
    s2 := r2.session else {
        Panic("expected rotated session ticket")
    }

    // Phase 3: Drop k1, keep [k2] — s2 resumes, while s1 falls back to full.
    keys3: [1]TicketKey = [k2]
    scfg.ticket_keys = &keys3
    ccfg.session = some(&s2)
    r3 := SeRunOnce(h, io, &l, &scfg, &ccfg, "api.example.test")
    Assert(r3.client.err == SeOk && r3.server.err == SeOk && r3.client.echoed)
    Assert(r3.client.resumed && r3.server.resumed)

    ccfg.session = some(&s1)
    r3b := SeRunOnce(h, io, &l, &scfg, &ccfg, "api.example.test")
    Assert(r3b.client.err == SeOk && r3b.server.err == SeOk && r3b.client.echoed)
    Assert(!r3b.client.resumed && !r3b.server.resumed)

    // Phase 4: Advance simulated wall clock past the 60 s ticket lifetime —
    // s2 expires and falls back cleanly to a full handshake.
    sm.Advance(time.Seconds(65))
    ccfg.session = some(&s2)
    r4 := SeRunOnce(h, io, &l, &scfg, &ccfg, "api.example.test")
    Assert(r4.client.err == SeOk && r4.server.err == SeOk && r4.client.echoed)
    Assert(!r4.client.resumed && !r4.server.resumed)
}

test "mTLS verifies clientAuth chains, rejects missing/untrusted/wrong-EKU certs, and preserves subject on resumption" (sys: &System) {
    a := sys.arena
    h := sys.heap
    p := try SeLoadPki(a)
    var sm := try sim.Sim.New(a, 303)
    defer sm.Free()
    io := sm.Io()
    l := try net.Listen(io, SeAddr)
    defer l.Close()

    std_ids: [1]Identity = [Identity(chain: p.api_chain, key: &p.api_key)]
    rawk: [32]u8 = [0x93; 32]
    var tk := TicketKey.FromBytes(rawk)
    defer tk.Wipe()
    tkeys: [1]TicketKey = [tk]

    var scfg := DefaultConfig
    scfg.identities = &std_ids
    scfg.client_cas = some(&p.client_cas)
    scfg.require_client_cert = true
    scfg.ticket_keys = &tkeys

    var ccfg := DefaultConfig
    ccfg.roots = some(&p.server_roots)
    ccfg.resume = true
    ccfg.client_identity = some(CertIdentity(chain: p.client_chain, key: SigningKey.Standard(key: &p.client_key)))

    // 1. Valid clientAuth certificate succeeds and exposes PeerCertSubject.
    r1 := SeRunOnce(h, io, &l, &scfg, &ccfg, "api.example.test")
    Assert(r1.client.err == SeOk && r1.server.err == SeOk && r1.client.echoed && r1.server.echoed)
    Assert(!r1.client.resumed && !r1.server.resumed)
    Assert(SeStrEq(&r1.server.subj, r1.server.subj_len, "CN=device-42.client.test"))
    Assert(SeStrEq(&r1.client.subj, r1.client.subj_len, "CN=api.example.test"))
    s_mtls := r1.session else {
        Panic("expected mTLS resumption ticket")
    }

    // 2. Resumed mTLS session preserves server PeerCertSubject without resending Certificate.
    var ccfg_res := ccfg
    ccfg_res.session = some(&s_mtls)
    r2 := SeRunOnce(h, io, &l, &scfg, &ccfg_res, "api.example.test")
    Assert(r2.client.err == SeOk && r2.server.err == SeOk && r2.client.echoed)
    Assert(r2.client.resumed && r2.server.resumed)
    Assert(SeStrEq(&r2.server.subj, r2.server.subj_len, "CN=device-42.client.test"))

    // 3. Missing client certificate rejected with certificate_required (116).
    var ccfg_none := DefaultConfig
    ccfg_none.roots = some(&p.server_roots)
    r3 := SeRunOnce(h, io, &l, &scfg, &ccfg_none, "api.example.test")
    Assert(r3.server.err == SeErrProtocol)
    Assert(r3.client.err == SeErrAlertBase + int(AlertCertificateRequired))

    // 4. Optional mTLS (require_client_cert: false) accepts missing client cert
    //    with empty PeerCertSubject, and its ticket cannot bypass require_client_cert.
    var scfg_opt := scfg
    scfg_opt.require_client_cert = false
    var ccfg_opt := ccfg_none
    ccfg_opt.resume = true
    r4 := SeRunOnce(h, io, &l, &scfg_opt, &ccfg_opt, "api.example.test")
    Assert(r4.client.err == SeOk && r4.server.err == SeOk && r4.client.echoed)
    Assert(r4.server.subj_len == 0)
    s_anon := r4.session else {
        Panic("expected optional-mTLS session ticket")
    }
    var ccfg_bypass := ccfg_none
    ccfg_bypass.resume = true
    ccfg_bypass.session = some(&s_anon)
    r4b := SeRunOnce(h, io, &l, &scfg, &ccfg_bypass, "api.example.test")
    Assert(r4b.server.err == SeErrProtocol)
    Assert(r4b.client.err == SeErrAlertBase + int(AlertCertificateRequired))

    // 5. Untrusted client CA fails with UnknownAuthority (server) / unknown_ca alert (48).
    var ccfg_rogue := DefaultConfig
    ccfg_rogue.roots = some(&p.server_roots)
    ccfg_rogue.client_identity = some(CertIdentity(chain: p.untrusted_chain, key: SigningKey.Standard(key: &p.untrusted_key)))
    r5 := SeRunOnce(h, io, &l, &scfg, &ccfg_rogue, "api.example.test")
    Assert(r5.server.err == SeErrUnknownCa)
    Assert(r5.client.err == SeErrAlertBase + int(AlertUnknownCa))

    // 6. Wrong EKU (serverAuth-only) client cert fails with BadUsage / bad_certificate alert (42).
    var ccfg_eku := DefaultConfig
    ccfg_eku.roots = some(&p.server_roots)
    ccfg_eku.client_identity = some(CertIdentity(chain: p.wrong_eku_chain, key: SigningKey.Standard(key: &p.wrong_eku_key)))
    r6 := SeRunOnce(h, io, &l, &scfg, &ccfg_eku, "api.example.test")
    Assert(r6.server.err == SeErrBadUsage)
    Assert(r6.client.err == SeErrAlertBase + int(AlertBadCertificate))

    // 7. Misconfigured server (require_client_cert without client_cas) fails closed.
    var scfg_bad := DefaultConfig
    scfg_bad.identities = &std_ids
    scfg_bad.require_client_cert = true
    r7 := SeRunOnce(h, io, &l, &scfg_bad, &ccfg_none, "api.example.test")
    Assert(r7.server.err == SeErrUnsupported)
}
