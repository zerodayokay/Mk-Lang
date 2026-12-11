// Why: Ed25519 is the common modern signature: small keys, deterministic
// signing and no nonce to get wrong.
//
// What: Ed25519 with FromSeed, Keypair, Sign and Verify, Ed25519Public with
// New and Verify (a public key decoded once), and EdClamp.
//
// How: RFC 8032 section 5.1 (pure, no context), over std.hash's SHA-512 and
// edwards.mk's group. A secret is seed || public (RFC 8032 5.1.5's 32-byte
// private key, then the encoded public key A), as Go's PrivateKey and
// libsodium's secret key. Verify is Go's crypto/ed25519.Verify: S must be
// below L, A is decoded as Go decodes it, and the check is cofactorless,
// R' = [S]B - [k]A compared bytewise with R. Ed25519Public keeps the
// decoded key as tables of the odd multiples of -A and of -[2^128]A, so its
// Verify skips the decoding and splits both scalars at bit 128, which halves
// the doublings (edwards.mk's PtDoubleMultHalves); the same point, so the
// same answers. Constant time: Sign's
// secret-dependent work is SHA-512, the comb multiply, ScReduce64 and
// ScMulAdd, all constant time; Verify handles public data only.

import std.hash

/// Ed25519 is the Ed25519 signature scheme of RFC 8032 (pure, no context).
/// A secret key is 64 bytes, the 32-byte seed then the 32-byte public key;
/// a public key is 32 bytes and a signature 64. Call FromSeed, Keypair,
/// Sign and Verify on the type; Ed25519Public verifies many signatures
/// under one public key.
export struct Ed25519 {}

// EdClamp is RFC 8032 5.1.5 step 2 on the first half of h: bits 0, 1, 2
// and 255 cleared, bit 254 set.
EdClamp(h: &[64]u8): [32]u8 {
    var s: [32]u8 = [0; 32]
    (mut s[..]).CopyFrom(h[0..32])
    s[0] = s[0] & 248
    s[31] = (s[31] & 127) | 64
    return s
}

/// Returns the secret key of a 32-byte seed: the seed, then the public key
/// A, the encoding of [s]B with s the clamped first half of SHA-512(seed)
/// (RFC 8032 5.1.5). The same seed always gives the same key, so storing
/// the seed stores the key. Constant time in the seed: one SHA-512 and one
/// fixed-base multiply; allocates nothing.
export Ed25519.FromSeed(seed: &[32]u8): [64]u8 {
    h := hash.Sha512(seed)
    s := EdClamp(&h)
    p := PtBaseMult(&s)
    a := PtBytes(&p)
    var out: [64]u8 = [0; 64]
    (mut out[0..32]).CopyFrom(seed)
    (mut out[32..64]).CopyFrom(&a)
    return out
}

/// Returns a new secret key, seed then public key, from 32 bytes of Random,
/// through FromSeed. The public key is secret[32..64]. Fails with Canceled
/// as Io.Random does. FromSeed's cost plus the system call; allocates
/// nothing.
export Ed25519.Keypair(io: Io): Canceled![64]u8 {
    var seed: [32]u8 = [0; 32]
    try Random(io, mut seed)
    return Ed25519.FromSeed(&seed)
}

/// Returns the signature R || S of msg under secret (RFC 8032 5.1.6).
/// Signing is deterministic: the same key and message give the same
/// signature, and no random source is used.
///
/// The public key is read from secret[32..64] and not checked. Signing with
/// a public half that does not belong to the seed leaks the secret scalar,
/// which lets anyone sign with the key, so secret must come from Keypair or
/// FromSeed, or be stored from one. Constant time in the secret: two SHA-512
/// passes over msg and one fixed-base multiply; allocates nothing.
export Ed25519.Sign(secret: &[64]u8, msg: []u8): [64]u8 {
    h := hash.Sha512(secret[0..32])
    s := EdClamp(&h)
    var rs := hash.Sha512State.New()
    rs.Bytes(h[32..64])
    rs.Bytes(msg)
    rh := rs.Sum()
    r := ScReduce64(&rh)
    rp := PtBaseMult(&r)
    re := PtBytes(&rp)
    var ks := hash.Sha512State.New()
    ks.Bytes(&re)
    ks.Bytes(secret[32..64])
    ks.Bytes(msg)
    kh := ks.Sum()
    k := ScReduce64(&kh)
    sv := ScMulAdd(&k, &s, &r)
    var sig: [64]u8 = [0; 64]
    (mut sig[0..32]).CopyFrom(&re)
    (mut sig[32..64]).CopyFrom(&sv)
    return sig
}

/// Reports whether sig is a valid signature of msg under public (RFC 8032
/// 5.1.7). It refuses an S at or above the group order, accepts a public
/// key whose y is not reduced below p, and checks without the cofactor:
/// [S]B - [k]A must encode to R byte for byte. A public key that is not a
/// point is false. Variable time, since every input is public: one SHA-512
/// pass over msg and one double-scalar multiply; allocates nothing. To
/// verify many signatures under one key, decode it once with
/// Ed25519Public.New.
export Ed25519.Verify(public: &[32]u8, msg: []u8, sig: &[64]u8): bool {
    sv := EdSigS(sig) else {
        return false
    }
    pa := PtFromBytes(public) else {
        return false
    }
    k := EdChallenge(public, msg, sig)
    na := PtNeg(&pa)
    rp := PtDoubleMult(&k, &na, &sv)
    return EdMatchesR(&rp, sig)
}

// EdSigS is sig's S when it is below the group order L, else none (RFC
// 8032 5.1.7 step 1): bits 253 to 255 must be clear and S canonical.
EdSigS(sig: &[64]u8): ?[32]u8 {
    if sig[63] & 224 != 0 {
        return none
    }
    var sv: [32]u8 = [0; 32]
    (mut sv[..]).CopyFrom(sig[32..64])
    if !ScCanonical(&sv) {
        return none
    }
    return some(sv)
}

// EdChallenge is k = SHA-512(R || A || msg) mod L (RFC 8032 5.1.7 step
// 2), with A the public key's 32 bytes as given: a key whose y is not
// reduced hashes its own bytes, not the point's canonical encoding.
EdChallenge(public: &[32]u8, msg: []u8, sig: &[64]u8): [32]u8 {
    var ks := hash.Sha512State.New()
    ks.Bytes(sig[0..32])
    ks.Bytes(public)
    ks.Bytes(msg)
    kh := ks.Sum()
    return ScReduce64(&kh)
}

// EdMatchesR reports whether rp encodes to sig's R byte for byte (RFC
// 8032 5.1.7 step 3, cofactorless).
EdMatchesR(rp: &Pt, sig: &[64]u8): bool {
    re := PtBytes(rp)
    return Equal(&re, sig[0..32])
}

/// Ed25519Public is an Ed25519 public key decoded once, for verifying many
/// signatures under one key: New does the decoding and the tables that
/// Ed25519.Verify would redo for every signature. It holds the key's 32
/// bytes and 32 precomputed multiples of the point (3,872 bytes in all) and
/// owns no memory. Public data only: nothing in it is secret.
export struct Ed25519Public {
    a: [32]u8
    at: [HalfN]Affine
    at128: [HalfN]Affine
}

/// Decodes public, a 32-byte Ed25519 public key, as Ed25519.Verify does: a
/// y not reduced below p is accepted, and the key keeps its bytes as
/// given, which every signature's hash reads. Fails with BadKey when public
/// is not the encoding of a point, a key under which Ed25519.Verify
/// refuses every signature. Variable time, since the key is public: less
/// work than one Ed25519.Verify; allocates nothing.
export Ed25519Public.New(public: &[32]u8): BadKey!Ed25519Public {
    pa := PtFromBytes(public) else {
        fail BadKey
    }
    na := PtNeg(&pa)
    na128 := PtTimes2e128(&na)
    return Ed25519Public(a: *public, at: HalfTable(&na), at128: HalfTable(&na128))
}

/// Reports whether sig is a valid signature of msg under the key, with
/// exactly Ed25519.Verify's answer for the key's bytes: S at or above the
/// group order is refused, and the check is cofactorless, [S]B - [k]A
/// encoded byte for byte against R. Variable time, since every input is
/// public: one SHA-512 pass over msg and a double-scalar multiply over the
/// scalars' 128-bit halves, about half the doublings of Ed25519.Verify's;
/// allocates nothing.
export Ed25519Public.Verify(&self, msg: []u8, sig: &[64]u8): bool {
    sv := EdSigS(sig) else {
        return false
    }
    k := EdChallenge(&self.a, msg, sig)
    rp := PtDoubleMultHalves(&k, &self.at, &self.at128, &sv)
    return EdMatchesR(&rp, sig)
}
