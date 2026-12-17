// Why: WebCrypto and server applications require RSA-OAEP encryption and
// decryption as well as RSA-PSS and RSASSA-PKCS1-v1_5 signing, built over
// constant-time private-key arithmetic without external dependencies.
//
// What: RsaPrivate (New, Public, Wipe), RsaOaepEncrypt, RsaOaepDecrypt,
// RsaPssSign and RsaPkcs1v15Sign.
//
// How: RFC 8017 RSAES-OAEP (section 7.1), RSASSA-PSS (section 8.1.1, salt
// length equal to the hash length matching RsaVerifyPss) and RSASSA-PKCS1-v1_5
// (section 8.2.1), over fixed-capacity constant-time Montgomery arithmetic
// (RsaMontCt using FiatAdd64/FiatSub64 and masked reduction, plus a 4-bit
// fixed-window exponentiation reading every table entry by mask). OAEP
// unpadding validates the leading zero byte, label hash and 0x00* || 0x01
// separator strictly in constant time.

import std.raw
import std.simd.kernel

const RsaPrivMaxBytes: int = 1024
const RsaPrivMaxLimbs: int = 128
const RsaPrivMaxHashBytes: int = 64
const RsaPssTrailerByte: u8 = 0xBC
const RsaPssZeroPadBytes: int = 8
const RsaPkcs1BlockTypeSign: u8 = 0x01
const RsaPkcs1PadByte: u8 = 0xFF
const RsaPkcs1PrefixBytes: int = 19
const RsaPkcs1MinOverhead: int = 11

/// RsaPrivate is an RSA private key (modulus n, public exponent e, private
/// exponent d) for 2048- to 8192-bit keys. It owns no heap memory: Wipe clears
/// the secret exponent and modulus bytes and marks the key unusable.
export struct RsaPrivate {
    n: [RsaPrivMaxBytes]u8
    d: [RsaPrivMaxBytes]u8
    e: u64
    k: int
}

// RsaCtCmpBelow returns 1 if a < b over l limbs, else 0, strictly constant time.
RsaCtBelow(a: &[128]u64, b: &[128]u64, l: int): u64 {
    var borrow: u64 = 0
    for i in 0..l {
        borrow = FiatSubBorrow(a[i], b[i], borrow)
    }
    return borrow
}

// RsaCtAtLeastTwo returns 1 if a >= 2 over l limbs, else 0, strictly constant time.
RsaCtAtLeastTwo(a: &[RsaPrivMaxLimbs]u64, l: int): u64 {
    var v: u64 = a[0] >> 1
    for i in 1..l {
        v |= a[i]
    }
    return (v | (0 -% v)) >> 63
}

// RsaCtCondSub sets out = x - n when hi != 0 or x >= n, else out = x, strictly
// constant time with masked selection over l limbs.
RsaCtCondSub(
    x: &[RsaPrivMaxLimbs]u64,
    hi: u64,
    n: &[RsaPrivMaxLimbs]u64,
    l: int,
    out: mut [RsaPrivMaxLimbs]u64,
) {
    var diff: [RsaPrivMaxLimbs]u64 = [0; RsaPrivMaxLimbs]
    var borrow: u64 = 0
    for i in 0..l {
        w := FiatSub64(x[i], n[i], borrow)
        diff[i] = w.d
        borrow = w.b
    }
    // Subtract iff (hi != 0) or (borrow == 0).
    hi_nz := (hi | (0 -% hi)) >> 63
    take := hi_nz | (borrow ^ 1)
    mask := 0 -% take
    for i in 0..l {
        out[i] = x[i] ^ ((x[i] ^ diff[i]) & mask)
    }
    kernel.WipeVal(mut diff)
}

// RsaMontCt computes out = a * b * R^-1 mod n over l limbs strictly in
// constant time using branchless carry chains and masked final reduction.
RsaMontCt(a: &[128]u64, b: &[128]u64, n: &[128]u64, n0: u64, l: int, out: mut [128]u64) {
    var t: [130]u64 = [0; 130]
    for i in 0..l {
        bi := b[i]
        var c: u64 = 0
        for j in 0..l {
            p := raw.Mul128(a[j], bi)
            w1 := FiatAdd64(t[j], p.lo, 0)
            w2 := FiatAdd64(w1.s, c, 0)
            t[j] = w2.s
            c = p.hi +% w1.c +% w2.c
        }
        s1 := FiatAdd64(t[l], c, 0)
        t[l] = s1.s
        t[l + 1] = s1.c
        m := t[0] *% n0
        p0 := raw.Mul128(m, n[0])
        w0 := FiatAdd64(t[0], p0.lo, 0)
        c = p0.hi +% w0.c
        for j in 1..l {
            p := raw.Mul128(m, n[j])
            w1 := FiatAdd64(t[j], p.lo, 0)
            w2 := FiatAdd64(w1.s, c, 0)
            t[j - 1] = w2.s
            c = p.hi +% w1.c +% w2.c
        }
        s2 := FiatAdd64(t[l], c, 0)
        t[l - 1] = s2.s
        t[l] = t[l + 1] +% s2.c
    }
    var low: [128]u64 = [0; 128]
    for i in 0..l {
        low[i] = t[i]
    }
    RsaCtCondSub(&low, t[l], n, l, out)
    kernel.WipeVal(mut t)
    kernel.WipeVal(mut low)
}

// RsaCtSelect sets out = table[nib] (nib in 0..15) by scanning all 16 entries
// with arithmetic masks, never indexing by secret nib.
RsaCtSelect(table: &[16][128]u64, nib: u64, l: int, out: mut [128]u64) {
    for i in 0..l {
        out[i] = table[0][i]
    }
    var k: u64 = 1
    for idx in 1..16 {
        // eq is 1 when k == nib, else 0.
        eq := ((k ^ nib) -% 1) >> 63
        mask := 0 -% eq
        for i in 0..l {
            out[i] = out[i] ^ ((out[i] ^ table[idx][i]) & mask)
        }
        k += 1
    }
}

// RsaMontParams computes n0 = -n^-1 mod 2^64 and rr = R^2 mod n (public n).
RsaMontParams(n_bytes: []u8, n: &[128]u64, l: int, rr: mut [128]u64): u64 {
    var inv: u64 = 1
    for _ in 0..6 {
        inv = inv *% (2 -% n[0] *% inv)
    }
    n0 := 0 -% inv
    bits := RsaBits(n_bytes)
    logr := 64 * l
    for i in 0..l {
        rr[i] = 0
    }
    rr[(bits - 1) / 64] = u64(1) << Cast[u64]((bits - 1) % 64)
    for _ in bits - 1..logr {
        RsaDouble(rr, n, l)
    }
    var i := 63
    for logr >> i <= l / 4 {
        i -= 1
    }
    for _ in 0..logr >> i {
        RsaDouble(rr, n, l)
    }
    var tmp: [128]u64 = [0; 128]
    for i > 0 {
        RsaMont(&rr, &rr, n, n0, l, mut tmp)
        *rr = tmp
        i -= 1
        if (logr >> i) & 1 == 1 {
            RsaDouble(rr, n, l)
        }
    }
    return n0
}

// RsaPrivateOp computes out = input^d mod n strictly in constant time in d and
// input using a 4-bit fixed-window Montgomery exponentiation over all k bytes
// of d. Returns false if input.Len() != k or input >= n.
RsaPrivateOp(priv: &RsaPrivate, input: []u8, out: mut []u8): bool {
    k := priv.k
    if k == 0 || input.Len() != k || out.Len() < k {
        return false
    }
    l := (k + 7) / 8
    var n: [128]u64 = [0; 128]
    RsaFromBytes(priv.n[0..k], mut n, l)
    var m: [128]u64 = [0; 128]
    RsaFromBytes(input, mut m, l)
    if RsaCtBelow(&m, &n, l) == 0 {
        kernel.WipeVal(mut m)
        return false
    }
    var rr: [128]u64 = [0; 128]
    n0 := RsaMontParams(priv.n[0..k], &n, l, mut rr)
    var one: [128]u64 = [0; 128]
    one[0] = 1
    var table: [16][128]u64 = [[0; 128]; 16]
    RsaMontCt(&one, &rr, &n, n0, l, mut table[0])
    RsaMontCt(&m, &rr, &n, n0, l, mut table[1])
    var tmp: [128]u64 = [0; 128]
    for i in 2..16 {
        RsaMontCt(&table[i - 1], &table[1], &n, n0, l, mut tmp)
        table[i] = tmp
    }
    var acc := table[0]
    var pick: [128]u64 = [0; 128]
    for i in 0..k {
        byte := priv.d[i]
        for _ in 0..4 {
            RsaMontCt(&acc, &acc, &n, n0, l, mut tmp)
            acc = tmp
        }
        RsaCtSelect(&table, u64(byte >> 4), l, mut pick)
        RsaMontCt(&acc, &pick, &n, n0, l, mut tmp)
        acc = tmp
        for _ in 0..4 {
            RsaMontCt(&acc, &acc, &n, n0, l, mut tmp)
            acc = tmp
        }
        RsaCtSelect(&table, u64(byte & 15), l, mut pick)
        RsaMontCt(&acc, &pick, &n, n0, l, mut tmp)
        acc = tmp
    }
    RsaMontCt(&acc, &one, &n, n0, l, mut tmp)
    RsaToBytes(&tmp, mut out[0..k])
    // Clear secret intermediates on stack with volatile stores.
    kernel.WipeVal(mut table)
    kernel.WipeVal(mut acc)
    kernel.WipeVal(mut tmp)
    kernel.WipeVal(mut pick)
    kernel.WipeVal(mut m)
    return true
}

/// Builds an RSA private key from big-endian modulus, public exponent and
/// big-endian private_exponent (leading zero bytes permitted on both). Fails
/// with BadKey unless modulus is odd and 2048 to 8192 bits long, exponent is
/// odd and from 3 to 2^32 - 1, and private_exponent is odd and in [3, n - 1].
/// O(k); allocates nothing.
export RsaPrivate.New(modulus: []u8, exponent: u64, private_exponent: []u8): Error!RsaPrivate {
    pub := try RsaPublic.New(modulus, exponent)
    k := pub.n.Len()
    if private_exponent.Len() == 0 {
        fail BadKey
    }
    var n_arr: [RsaPrivMaxBytes]u8 = [0; RsaPrivMaxBytes]
    var d_arr: [RsaPrivMaxBytes]u8 = [0; RsaPrivMaxBytes]
    (mut n_arr[0..k]).CopyFrom(pub.n)
    // Load private_exponent into fixed-width big-endian d_arr[0..k] without
    // branching on secret leading-zero bytes; check any extra prefix bytes > k.
    var extra_nz: u32 = 0
    if private_exponent.Len() > k {
        extra := private_exponent.Len() - k
        for i in 0..extra {
            extra_nz |= u32(private_exponent[i])
        }
        (mut d_arr[0..k]).CopyFrom(private_exponent[extra..private_exponent.Len()])
    } else {
        (mut d_arr[k - private_exponent.Len()..k]).CopyFrom(private_exponent)
    }
    l := (k + 7) / 8
    var n_limbs: [RsaPrivMaxLimbs]u64 = [0; RsaPrivMaxLimbs]
    var d_limbs: [RsaPrivMaxLimbs]u64 = [0; RsaPrivMaxLimbs]
    RsaFromBytes(n_arr[0..k], mut n_limbs, l)
    RsaFromBytes(d_arr[0..k], mut d_limbs, l)
    is_odd := u64(d_arr[k - 1] & 1)
    valid := (if extra_nz == 0 { u64(1) } else { u64(0) }) & is_odd & RsaCtAtLeastTwo(
        &d_limbs,
        l,
    ) & RsaCtBelow(
        &d_limbs,
        &n_limbs,
        l,
    )
    kernel.WipeVal(mut d_limbs)
    if valid == 0 {
        Wipe(mut d_arr[0..k])
        fail BadKey
    }
    return RsaPrivate(n: n_arr, d: d_arr, e: exponent, k)
}

/// Returns the corresponding RsaPublic view borrowing self. Fails with BadKey
/// after Wipe. O(1); allocates nothing.
export RsaPrivate.Public(&self): Error!RsaPublic from self {
    if self.k == 0 {
        fail BadKey
    }
    return try RsaPublic.New(self.n[0..self.k], self.e)
}

/// Wipes the private exponent and modulus bytes and marks the key unusable.
/// Cannot fail. O(k); allocates nothing.
export RsaPrivate.Wipe(mut self) {
    Wipe(mut self.d)
    Wipe(mut self.n)
    self.e = 0
    self.k = 0
}

/// Encrypts plain under public using RSAES-OAEP (RFC 8017 section 7.1.1) with
/// hash h (used for both label hashing and MGF1) and optional label, writing
/// the k-byte ciphertext into out and returning k. Fails with Canceled if
/// Io.Random cancels, or BadLength when plain exceeds k - 2 * HashLen(h) - 2
/// bytes or out is shorter than k. O(k^2 log e); allocates nothing.
export RsaOaepEncrypt(
    io: Io,
    public: &RsaPublic,
    h: HashKind,
    label: []u8,
    plain: []u8,
    out: mut []u8,
): Canceled|Error!int {
    k := public.n.Len()
    hl := HashLen(h)
    if k < 2 * hl + 2 || plain.Len() > k - 2 * hl - 2 || out.Len() < k {
        fail BadLength
    }
    var seed: [64]u8 = [0; 64]
    try Random(io, mut seed[0..hl])
    var em: [1024]u8 = [0; 1024]
    db_off := 1 + hl
    RsaHash(h, label, label[0..0], label[0..0], mut em[db_off..db_off + hl])
    sep_at := k - plain.Len() - 1
    em[sep_at] = 1
    if plain.Len() > 0 {
        (mut em[k - plain.Len()..k]).CopyFrom(plain)
    }
    RsaMgf1Xor(h, seed[0..hl], mut em[db_off..k])
    RsaMgf1Xor(h, em[db_off..k], mut seed[0..hl])
    (mut em[1..db_off]).CopyFrom(seed[0..hl])
    ok := RsaPublicOp(public, em[0..k], mut out[0..k])
    Wipe(mut seed)
    Wipe(mut em[0..k])
    if !ok {
        fail BadKey
    }
    return k
}

/// Decrypts cipher under private using RSAES-OAEP (RFC 8017 section 7.1.2)
/// with hash h and optional label, writing the recovered plaintext to out and
/// returning its length. Validates the leading zero byte, label hash and
/// padding separator strictly in constant time; fails with BadKey after Wipe,
/// BadLength when cipher is not k bytes or out is shorter than the recovered
/// plaintext, and BadTag on any decryption or padding failure (never
/// distinguishing failure reasons). O(k^3) word ops; allocates nothing.
export RsaOaepDecrypt(
    private: &RsaPrivate,
    h: HashKind,
    label: []u8,
    cipher: []u8,
    out: mut []u8,
): Error!int {
    k := private.k
    if k == 0 {
        fail BadKey
    }
    hl := HashLen(h)
    if k < 2 * hl + 2 || cipher.Len() != k {
        fail BadLength
    }
    var em: [1024]u8 = [0; 1024]
    if !RsaPrivateOp(private, cipher, mut em[0..k]) {
        Wipe(mut em[0..k])
        fail BadTag
    }
    db_off := 1 + hl
    dbl := k - hl - 1
    var seed: [64]u8 = [0; 64]
    (mut seed[0..hl]).CopyFrom(em[1..db_off])
    RsaMgf1Xor(h, em[db_off..k], mut seed[0..hl])
    RsaMgf1Xor(h, seed[0..hl], mut em[db_off..k])
    Wipe(mut seed[0..hl])
    var lhash: [64]u8 = [0; 64]
    RsaHash(h, label, label[0..0], label[0..0], mut lhash[0..hl])
    // Constant-time OAEP validation: Y == 0, DB[0..hl] == lHash, and PS || 0x01.
    var bad: u32 = u32(em[0])
    for i in 0..hl {
        bad |= u32(em[db_off + i] ^ lhash[i])
    }
    var looking: u32 = 1
    var found: u32 = 0
    var sep_idx: u32 = 0
    for i in hl..dbl {
        b := u32(em[db_off + i])
        is_zero := ((b | (0 -% b)) >> 31) ^ 1
        is_one := (((b ^ 1) | (0 -% (b ^ 1))) >> 31) ^ 1
        hit_one := looking & is_one
        sep_idx |= Trunc[u32](i) & (0 -% hit_one)
        found |= hit_one
        bad |= looking & (is_zero ^ 1) & (is_one ^ 1)
        looking &= is_one ^ 1
    }
    bad |= found ^ 1
    if bad != 0 {
        Wipe(mut em[0..k])
        Wipe(mut lhash)
        fail BadTag
    }
    msg_start := db_off + int(sep_idx) + 1
    msg_len := k - msg_start
    if out.Len() < msg_len {
        Wipe(mut em[0..k])
        Wipe(mut lhash)
        fail BadLength
    }
    if msg_len > 0 {
        (mut out[0..msg_len]).CopyFrom(em[msg_start..k])
    }
    Wipe(mut em[0..k])
    Wipe(mut lhash)
    return msg_len
}

/// Signs digest under private using RSASSA-PSS (RFC 8017 section 8.1.1 /
/// EMSA-PSS-ENCODE section 9.1.1) with hash h for both digest and MGF1 and a
/// fresh random salt of HashLen(h) bytes (matching RsaVerifyPss). Writes the
/// k-byte signature into out and returns k. Fails with Canceled if Io.Random
/// cancels, BadKey after Wipe, or BadLength on invalid digest/output lengths.
/// O(k^3) word ops; allocates nothing.
export RsaPssSign(
    io: Io,
    private: &RsaPrivate,
    h: HashKind,
    digest: []u8,
    out: mut []u8,
): Canceled|Error!int {
    k := private.k
    if k == 0 {
        fail BadKey
    }
    hl := HashLen(h)
    if digest.Len() != hl || out.Len() < k {
        fail BadLength
    }
    embits := RsaBits(private.n[0..k]) - 1
    emlen := (embits + 7) / 8
    sl := hl
    if emlen < hl + sl + 2 {
        fail BadLength
    }
    var salt: [RsaPrivMaxHashBytes]u8 = [0; RsaPrivMaxHashBytes]
    try Random(io, mut salt[0..sl])
    var zeros: [RsaPssZeroPadBytes]u8 = [0; RsaPssZeroPadBytes]
    var hh: [RsaPrivMaxHashBytes]u8 = [0; RsaPrivMaxHashBytes]
    RsaHash(h, &zeros, digest, salt[0..sl], mut hh[0..hl])
    var m: [RsaPrivMaxBytes]u8 = [0; RsaPrivMaxBytes]
    at := if emlen < k { 1 } else { 0 }
    dbl := emlen - hl - 1
    m[at + dbl - sl - 1] = 1
    (mut m[at + dbl - sl..at + dbl]).CopyFrom(salt[0..sl])
    RsaMgf1Xor(h, hh[0..hl], mut m[at..at + dbl])
    zbits := 8 * emlen - embits
    if zbits > 0 {
        m[at] = m[at] & Trunc[u8](0xFF >> zbits)
    }
    (mut m[at + dbl..at + dbl + hl]).CopyFrom(hh[0..hl])
    m[at + emlen - 1] = RsaPssTrailerByte
    ok := RsaPrivateOp(private, m[0..k], mut out[0..k])
    Wipe(mut salt)
    Wipe(mut hh)
    Wipe(mut m[0..k])
    if !ok {
        fail BadKey
    }
    return k
}

/// Signs digest under private using RSASSA-PKCS1-v1_5 (RFC 8017 section 8.2.1)
/// with hash h (matching RsaVerifyPkcs1), writing the k-byte signature into
/// out and returning k. Fails with BadKey after Wipe, or BadLength on invalid
/// digest/output lengths. O(k^3) word ops; allocates nothing.
export RsaPkcs1v15Sign(private: &RsaPrivate, h: HashKind, digest: []u8, out: mut []u8): Error!int {
    k := private.k
    if k == 0 {
        fail BadKey
    }
    hl := HashLen(h)
    t := RsaPkcs1PrefixBytes + hl
    if digest.Len() != hl || k < t + RsaPkcs1MinOverhead || out.Len() < k {
        fail BadLength
    }
    var em: [RsaPrivMaxBytes]u8 = [0; RsaPrivMaxBytes]
    em[1] = RsaPkcs1BlockTypeSign
    for i in 2..k - t - 1 {
        em[i] = RsaPkcs1PadByte
    }
    p := RsaPrefix(h)
    (mut em[k - t..k - hl]).CopyFrom(&p)
    (mut em[k - hl..k]).CopyFrom(digest)
    ok := RsaPrivateOp(private, em[0..k], mut out[0..k])
    Wipe(mut em[0..k])
    if !ok {
        fail BadKey
    }
    return k
}
