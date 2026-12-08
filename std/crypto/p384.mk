// Why: WebCrypto and server applications require NIST P-384 key generation,
// ECDH key agreement and ECDSA signing alongside P-384 verification.
//
// What: EcP384Secret (Generate, FromBytes, Public, Wipe), EcdhP384,
// EcdsaP384Sign and EcdsaP384Verify.
//
// How: builds directly on ec_p384.mk's constant-time projective arithmetic
// (P384PtMul, P384Generator, P384nDecode, P384nInvert, P384nMul, P384nAdd,
// P384nReduce, P384PtBytes, P384PtXBytes, P384PtFromBytes) and ecdsa.mk's
// RFC 6979 HMAC_DRBG and signature codecs. EcdsaP384Verify delegates to
// EcdsaVerify so verification's variable-time Vt functions stay reachable only
// through EcdsaVerify.

const P384ScalarBytes: int = 48
const P384PublicBytes: int = 97

/// EcP384Secret is a NIST P-384 secret key: a scalar d in [1, n - 1] stored as
/// 48 big-endian bytes. It owns no memory: a copy is a copy of the secret, and
/// Wipe clears only the copy it is called on.
export struct EcP384Secret {
    d: [P384ScalarBytes]u8
}

// EcP384Valid reports whether b (48 big-endian bytes) is a P-384 scalar in
// [1, n - 1].
EcP384Valid(b: []u8): bool {
    d := P384nDecode(b) else {
        return false
    }
    return P384nIsZero(&d) == 0
}

/// Generates a new NIST P-384 secret key from Random using FIPS 186-5 A.4.2
/// rejection sampling until a 48-byte scalar falls in [1, n - 1]. Fails with
/// Canceled when Io.Random does. One system call per draw; allocates nothing.
export EcP384Secret.Generate(io: Io): Canceled|Error!EcP384Secret {
    var b: [P384ScalarBytes]u8 = [0; P384ScalarBytes]
    for true {
        try Random(io, mut b[..])
        if EcP384Valid(b[..]) {
            break
        }
    }
    s := EcP384Secret(d: b)
    Wipe(mut b[..])
    return s
}

/// Returns the P-384 secret whose scalar is b (48 big-endian bytes, SEC 1
/// 2.3.6). Fails with BadLength when b is not 48 bytes, and with BadKey when
/// the scalar is zero or not below the group order n. O(1); allocates nothing.
export EcP384Secret.FromBytes(b: []u8): Error!EcP384Secret {
    if b.Len() != P384ScalarBytes {
        fail BadLength
    }
    if !EcP384Valid(b) {
        fail BadKey
    }
    var d: [P384ScalarBytes]u8 = [0; P384ScalarBytes]
    (mut d[..]).CopyFrom(b)
    return EcP384Secret(d: d)
}

/// Writes the public key d G as an uncompressed SEC 1 point (97 bytes: 0x04 ||
/// x || y) to the front of out and returns 97. Fails with BadLength when out
/// is shorter, or BadKey after Wipe. Constant time in the secret; allocates
/// nothing.
export EcP384Secret.Public(&self, out: mut []u8): Error!int {
    if out.Len() < P384PublicBytes {
        fail BadLength
    }
    if !EcP384Valid(self.d[..]) {
        fail BadKey
    }
    g := P384Generator
    p := P384PtMul(&g, self.d[..])
    if !P384PtBytes(&p, mut out[0..P384PublicBytes]) {
        fail BadKey
    }
    return P384PublicBytes
}

/// Clears the secret scalar with Wipe, rendering the secret unusable (BadKey).
/// Cannot fail. O(1); allocates nothing.
export EcP384Secret.Wipe(mut self) {
    Wipe(mut self.d[..])
}

/// Writes the P-384 ECDH shared secret (the 48-byte big-endian x coordinate of
/// d Q, SEC 1 3.3.1) of secret and the peer's 97-byte uncompressed SEC 1
/// public key into out. Pass through HkdfExtract before using as a symmetric
/// key. Fails with BadLength when out is not 48 bytes, and with BadKey when
/// peer is not a valid uncompressed P-384 point or secret was wiped. Constant
/// time in the secret; allocates nothing.
export EcdhP384(secret: &EcP384Secret, peer: []u8, out: mut []u8): Error!void {
    if out.Len() != P384ScalarBytes {
        fail BadLength
    }
    q := P384PtFromBytes(peer) else {
        fail BadKey
    }
    if !EcP384Valid(secret.d[..]) {
        fail BadKey
    }
    p := P384PtMul(&q, secret.d[..])
    var x: [48]u8 = [0; 48]
    if !P384PtXBytes(&p, mut x[..]) {
        fail BadKey
    }
    (mut out[..]).CopyFrom(x[..])
    Wipe(mut x[..])
}

// DrbgNext48 draws 48 bytes from RFC 6979 HMAC_DRBG (step h.2 looping when
// HashLen < 48, e.g. SHA-256 with P-384) and advances K, V per step h.3.
DrbgNext48(g: mut Drbg, out: mut [48]u8) {
    n := HashLen(g.h)
    var t: [64]u8 = [0; 64]
    var zero: [1]u8 = [0]
    var done := 0
    for done < 48 {
        DrbgMac(g.h, g.k[0..n], g.v[0..n], zero[0..0], zero[0..0], zero[0..0], mut t[..])
        (mut g.v[0..n]).CopyFrom(t[0..n])
        take := if 48 - done < n { 48 - done } else { n }
        (mut out[done..done + take]).CopyFrom(t[0..take])
        done += take
    }
    DrbgMac(g.h, g.k[0..n], g.v[0..n], zero[..], zero[0..0], zero[0..0], mut t[..])
    (mut g.k[0..n]).CopyFrom(t[0..n])
    DrbgMac(g.h, g.k[0..n], g.v[0..n], zero[0..0], zero[0..0], zero[0..0], mut t[..])
    (mut g.v[0..n]).CopyFrom(t[0..n])
    Wipe(mut t[..])
}

/// Writes the P-384 ECDSA signature (FIPS 186-5) of digest under secret in
/// format (96 bytes Fixed, at most 104 bytes Der) to the front of out and
/// returns its length. Nonces are derived deterministically via RFC 6979
/// (SHA-384 for 48-byte digests, SHA-512 for 64-byte digests, SHA-256
/// otherwise). Fails with BadLength for an empty digest or short out, and with
/// BadKey for a wiped secret. Constant time in secret and nonce; allocates
/// nothing.
export EcdsaP384Sign(secret: &EcP384Secret, digest: []u8, format: SigFormat, out: mut []u8): Error!int {
    if digest.Len() == 0 {
        fail BadLength
    }
    d := P384nDecode(secret.d[..]) else {
        fail BadKey
    }
    if P384nIsZero(&d) == 1 {
        fail BadKey
    }
    e := P384nDigest(digest)
    var m: [48]u8 = [0; 48]
    P384nEncode(&e, mut m[..])
    var g := Drbg.New(NonceHash(digest.Len()), secret.d[..], m[..])
    var kb: [48]u8 = [0; 48]
    var r: [6]u64 = [0; 6]
    var s: [6]u64 = [0; 6]
    base := P384Generator
    for true {
        DrbgNext48(mut g, mut kb)
        k := P384nDecode(kb[..]) else {
            continue
        }
        if P384nIsZero(&k) == 1 {
            continue
        }
        rp := P384PtMul(&base, kb[..])
        var x: [48]u8 = [0; 48]
        _ = P384PtXBytes(&rp, mut x[..])
        r = P384nReduce(x[..])
        ki := P384nInvert(&k)
        var t := P384nMul(&r, &d)
        t = P384nAdd(&t, &e)
        s = P384nMul(&ki, &t)
        if P384nIsZero(&r) == 0 && P384nIsZero(&s) == 0 {
            break
        }
    }
    Wipe(mut kb[..])
    Wipe(mut g.k[..])
    Wipe(mut g.v[..])
    var rb: [48]u8 = [0; 48]
    var sb: [48]u8 = [0; 48]
    P384nEncode(&r, mut rb[..])
    P384nEncode(&s, mut sb[..])
    return try SigEncode(format, rb[..], sb[..], mut out[..])
}

/// Reports whether sig, in format, is a valid P-384 ECDSA signature of digest
/// under public (97-byte uncompressed SEC 1 point). Delegates to EcdsaVerify
/// with Curve.P384. Variable time (all inputs public); allocates nothing.
export EcdsaP384Verify(public: []u8, digest: []u8, format: SigFormat, sig: []u8): bool {
    return EcdsaVerify(public, Curve.P384, digest, format, sig)
}
