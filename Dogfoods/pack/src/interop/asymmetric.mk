// Why: an installation can have a working hash and still fail to read
// signatures or exchange a wrapped record with a different build.
// What: check published signatures and two-party agreement.
// How: keep all inputs local to the diagnostic. Compare exact reference
// bytes where available and wipe the generated private state on exit.

import std.crypto
import std.encoding
import std.hash

SignedRecords(a: &Arena): Error!void {
    // The empty message in RFC 8032 section 7.1.
    public := try encoding.HexDecode(a, EdPublic)
    signature := try encoding.HexDecode(a, EdSignature)
    if public.Len() != 32 || signature.Len() != 64 { fail Mismatch }
    var key: [32]u8 = [0; 32]
    var sig: [64]u8 = [0; 64]
    (mut key[..]).CopyFrom(public)
    (mut sig[..]).CopyFrom(signature)
    verifier := try crypto.Ed25519Public.New(&key)
    if !verifier.Verify(b"", &sig) || verifier.Verify(b"different record", &sig) {
        fail Mismatch
    }
}

Agreement(a: &Arena, io: Io): Error!void {
    // The RFC 6979 P-384 fixture uses a fixed-width signature.
    var fixture := try crypto.EcP384Secret.FromBytes(try encoding.HexDecode(a, P384Fixture))
    defer fixture.Wipe()
    var public: [97]u8 = [0; 97]
    n := try fixture.Public(mut public)
    try Expect(a, public[..n], P384Public)
    digest := hash.Sha384(b"sample")
    var sig: [96]u8 = [0; 96]
    form := crypto.SigFormat.Fixed
    size := try crypto.EcdsaP384Sign(&fixture, &digest, form, mut sig)
    try Expect(a, sig[..size], P384Signature)
    if !crypto.EcdsaP384Verify(public[..n], &digest, form, sig[..size]) {
        fail Mismatch
    }

    var peer := try crypto.EcP384Secret.Generate(io)
    defer peer.Wipe()
    var other: [97]u8 = [0; 97]
    m := try peer.Public(mut other)
    var left: [48]u8 = [0; 48]
    var right: [48]u8 = [0; 48]
    defer crypto.Wipe(mut left)
    defer crypto.Wipe(mut right)
    try crypto.EcdhP384(&fixture, other[..m], mut left)
    try crypto.EcdhP384(&peer, public[..n], mut right)
    if !crypto.Equal(&left, &right) { fail Mismatch }
}

Envelope(a: &Arena, io: Io): Error!void {
    // Public sample key and reference signature from the Go cross-check
    // in std/crypto/tests_webcrypto.mk.
    modulus := try encoding.HexDecode(a, RsaModulus)
    exponent := try encoding.HexDecode(a, RsaExponent)
    var fixture := try crypto.RsaPrivate.New(modulus, 65537, exponent)
    defer fixture.Wipe()
    pub := try fixture.Public()
    kind := crypto.HashKind.Sha256
    digest := hash.Sha256(b"hello rsa")
    var buf: [256]u8 = [0; 256]
    n := try crypto.RsaPkcs1v15Sign(&fixture, kind, &digest, mut buf)
    try Expect(a, buf[..n], RsaSignature)
    if !crypto.RsaVerifyPkcs1(&pub, kind, &digest, buf[..n]) { fail Mismatch }
    pss := try crypto.RsaPssSign(io, &fixture, kind, &digest, mut buf)
    if !crypto.RsaVerifyPss(&pub, kind, &digest, buf[..pss]) { fail Mismatch }
    label := b"pack-doctor"
    record := b"public fixture"
    size := try crypto.RsaOaepEncrypt(io, &pub, kind, label, record, mut buf)
    var plain: [256]u8 = [0; 256]
    defer crypto.Wipe(mut plain)
    got := try crypto.RsaOaepDecrypt(&fixture, kind, label, buf[..size], mut plain)
    if !crypto.Equal(record, plain[..got]) { fail Mismatch }
}
