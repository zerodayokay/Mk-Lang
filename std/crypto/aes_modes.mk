// Why: WebCrypto and legacy/wrapping protocols need AES-CBC (PKCS#7), AES-CTR
// (big-endian counter) and AES-KW (RFC 3394) in addition to AES-GCM, all built
// over constant-time bitsliced AES without cache-timing leaks.
//
// What: Aes.Decrypt, AesCbcEncrypt, AesCbcDecrypt, AesCtr, AesKeyWrap and
// AesKeyUnwrap, over bitsliced constant-time AES decryption (AesInvSbox,
// AesInvShiftRows, AesInvMixColumns, AesDecrypt4).
//
// How: reuses aes.mk's compressed bitsliced round keys sk and AesSbox /
// AesMixColumns without altering aes.mk's disassembly. AesInvSbox applies
// AesInvAffine before and after AesSbox (since S^-1(y) = A^-1(S(A^-1(y^0x63))^0x63)),
// AesInvMixColumns applies M^2 = 1 + 0x04*(1 + x^2) followed by AesMixColumns
// (since M^4 = I in GF(2^8)[x]/(x^4 + 1)), and PKCS#7 unpadding validates all
// 16 bytes of the final block strictly with bitwise masks.

import std.simd.kernel

const AesBlockBytes: int = 16
const AesQuadBlockBytes: int = 64
const AesKey128Bytes: int = 16
const AesKey192Bytes: int = 24
const AesKey256Bytes: int = 32
const Aes192Rounds: int = 12
const AesKeySchedBytes: int = 240
const AesCtrMaxBits: int = 128
const AesCtrSafeShiftBits: int = 62
const AesKwHalfBlockBytes: int = 8
const AesKwMinPlainBytes: int = 16
const AesKwMinWrappedBytes: int = 24
const AesKwRounds: int = 6

// AesInvAffine applies A^-1(x ^ 0x63) = A^-1(x) ^ 0x05 to every byte of the
// bitsliced state q (FIPS 197 section 5.3.2). Constant time, zero branches.
AesInvAffine(q: mut [8]u64) {
    q0 := q[0]
    q1 := q[1]
    q2 := q[2]
    q3 := q[3]
    q4 := q[4]
    q5 := q[5]
    q6 := q[6]
    q7 := q[7]
    *q = [
        ~(q2 ^ q5 ^ q7),
        q3 ^ q6 ^ q0,
        ~(q4 ^ q7 ^ q1),
        q5 ^ q0 ^ q2,
        q6 ^ q1 ^ q3,
        q7 ^ q2 ^ q4,
        q0 ^ q3 ^ q5,
        q1 ^ q4 ^ q6,
    ]
}

// AesInvSbox applies the inverse AES S-box to every byte of the bitsliced
// state q in constant time using the identity S^-1 = InvAffine o S o InvAffine.
AesInvSbox(q: mut [8]u64) {
    AesInvAffine(q)
    AesSbox(q)
    AesInvAffine(q)
}

// AesInvShiftRows is the exact inverse of aes.mk's AesShiftRows.
AesInvShiftRows(q: mut [8]u64) {
    for i in 0..8 {
        x := q[i]
        q[i] = (x & 0x000000000000FFFF) | ((x & 0x000000000FFF0000) << 4) |
            ((x & 0x00000000F0000000) >> 12) | ((x & 0x0000FF0000000000) >> 8) |
            ((x & 0x000000FF00000000) << 8) | ((x & 0xFFF0000000000000) >> 4) |
            ((x & 0x000F000000000000) << 12)
    }
}

// AesInvMixColumns is FIPS 197's InvMixColumns on the bitsliced state:
// applies M^2(q) = q ^ mul4(q ^ rotr32(q)) then AesMixColumns (since M^3 = M^-1).
AesInvMixColumns(q: mut [8]u64) {
    a0 := q[0] ^ AesRotr32(q[0])
    a1 := q[1] ^ AesRotr32(q[1])
    a2 := q[2] ^ AesRotr32(q[2])
    a3 := q[3] ^ AesRotr32(q[3])
    a4 := q[4] ^ AesRotr32(q[4])
    a5 := q[5] ^ AesRotr32(q[5])
    a6 := q[6] ^ AesRotr32(q[6])
    a7 := q[7] ^ AesRotr32(q[7])
    *q = [
        q[0] ^ a6,
        q[1] ^ a7 ^ a6,
        q[2] ^ a0 ^ a7,
        q[3] ^ a1 ^ a6,
        q[4] ^ a2 ^ a7 ^ a6,
        q[5] ^ a3 ^ a7,
        q[6] ^ a4,
        q[7] ^ a5,
    ]
    AesMixColumns(q)
}

// AesDecrypt4 decrypts the four 16-byte blocks of src[0..64] into dst[0..64]
// under the compressed bitsliced round keys sk with nr rounds, constant time.
AesDecrypt4(sk: []u8, nr: int, src: []u8, dst: mut []u8) {
    var q: [8]u64 = [0; 8]
    for i in 0..4 {
        b := AesInterleaveIn(Le32(src, 16 * i), Le32(src, 16 * i + 4), Le32(src, 16 * i + 8), Le32(src, 16 * i + 12))
        q[i] = b.lo
        q[i + 4] = b.hi
    }
    AesOrtho(mut q)
    AesAddRoundKey(mut q, sk, nr)
    var u := nr - 1
    for u >= 1 {
        AesInvShiftRows(mut q)
        AesInvSbox(mut q)
        AesAddRoundKey(mut q, sk, u)
        AesInvMixColumns(mut q)
        u -= 1
    }
    AesInvShiftRows(mut q)
    AesInvSbox(mut q)
    AesAddRoundKey(mut q, sk, 0)
    AesOrtho(mut q)
    for i in 0..4 {
        AesInterleaveOut(q[i], q[i + 4], dst, 16 * i)
    }
}

// AesBlockDecrypt decrypts one 16-byte block under sk/nr in constant time.
AesBlockDecrypt(sk: []u8, nr: int, b: &[16]u8): [16]u8 {
    var s: [64]u8 = [0; 64]
    var e: [64]u8 = [0; 64]
    (mut s[0..16]).CopyFrom(b[..])
    (mut s[16..32]).CopyFrom(b[..])
    (mut s[32..48]).CopyFrom(b[..])
    (mut s[48..64]).CopyFrom(b[..])
    AesDecrypt4(sk, nr, s[..], mut e[..])
    var r: [16]u8 = [0; 16]
    (mut r[..]).CopyFrom(e[0..16])
    return r
}

/// Returns AES^-1(K, block), block decrypted under the key. Fails with BadKey
/// after Wipe. Constant time in the key and the block. O(1); allocates nothing.
export Aes.Decrypt(&self, block: &[16]u8): BadKey![16]u8 {
    if self.nr == 0 {
        fail BadKey
    }
    return AesBlockDecrypt(self.sk[..], self.nr, block)
}

// AesValidKeyLen reports whether n is 16, 24 or 32 (AES-128/192/256).
AesValidKeyLen(n: int): bool {
    return n == AesKey128Bytes || n == AesKey192Bytes || n == AesKey256Bytes
}

// AesModeBlockEnc encrypts one 16-byte block for 128-, 192- or 256-bit keys
// (the hardware kernel takes 128 and 256; 192 uses portable AesEncrypt4).
AesModeBlockEnc(rk: []u8, sk: []u8, nr: int, b: &[AesBlockBytes]u8): [AesBlockBytes]u8 {
    if nr != Aes192Rounds {
        return AesBlock(rk, sk, nr, b)
    }
    var s: [64]u8 = [0; 64]
    var e: [64]u8 = [0; 64]
    (mut s[0..16]).CopyFrom(b[..])
    (mut s[16..32]).CopyFrom(b[..])
    (mut s[32..48]).CopyFrom(b[..])
    (mut s[48..64]).CopyFrom(b[..])
    AesEncrypt4(sk, nr, s[..], mut e[..])
    var r: [16]u8 = [0; 16]
    (mut r[..]).CopyFrom(e[0..16])
    return r
}

/// Encrypts plain with AES-CBC (128-, 192- or 256-bit key) and PKCS#7 padding
/// under iv, writing plain.Len() + (16 - plain.Len() % 16) bytes into out and
/// returning the ciphertext length. Fails with BadLength when key is not 16,
/// 24 or 32 bytes or out is too short (leaving out unchanged). Constant time
/// in key and plaintext. O(n); allocates nothing.
export AesCbcEncrypt(key: []u8, iv: &[16]u8, plain: []u8, out: mut []u8): BadLength!int {
    if !AesValidKeyLen(key.Len()) {
        fail BadLength
    }
    pad := 16 - (plain.Len() % 16)
    need := plain.Len() + pad
    if out.Len() < need {
        fail BadLength
    }
    var rk: [240]u8 = [0; 240]
    var sk: [240]u8 = [0; 240]
    nr := AesSchedule(key, mut rk, mut sk)
    var chain := *iv
    var blk: [16]u8 = [0; 16]
    full := plain.Len() - (plain.Len() % 16)
    var off := 0
    for off < full {
        for i in 0..16 {
            blk[i] = plain[off + i] ^ chain[i]
        }
        chain = AesModeBlockEnc(rk[..], sk[..], nr, &blk)
        (mut out[off..off + 16]).CopyFrom(chain[..])
        off += 16
    }
    rem := plain.Len() - full
    for i in 0..rem {
        blk[i] = plain[full + i] ^ chain[i]
    }
    pb := Trunc[u8](pad)
    for i in rem..16 {
        blk[i] = pb ^ chain[i]
    }
    chain = AesModeBlockEnc(rk[..], sk[..], nr, &blk)
    (mut out[full..full + 16]).CopyFrom(chain[..])
    Wipe(mut rk[..])
    Wipe(mut sk[..])
    Wipe(mut blk[..])
    return need
}

// Pkcs7Check validates PKCS#7 padding on a 16-byte decrypted block strictly in
// constant time: returns (valid: 1 or 0, pad: 1..16 when valid).
Pkcs7Check(blk: &[16]u8): (ok: u32, pad: int) {
    p := u32(blk[15])
    // Valid range: 1 <= p <= 16.
    ge1 := (0 -% p) >> 31
    le16 := (p -% 17) >> 31
    var bad: u32 = (ge1 & le16) ^ 1
    for i in 0..16 {
        // in_pad is all 1s when i >= 16 - p (i.e. 16 - i <= p, so 16 - i - 1 < p).
        dist := Trunc[u32](16 - i)
        in_pad := 0 -% ((dist -% 1 -% p) >> 31)
        bad |= (u32(blk[i]) ^ p) & in_pad
    }
    is_ok := ((bad | (0 -% bad)) >> 31) ^ 1
    return (ok: is_ok, pad: int(p))
}

/// Decrypts AES-CBC ciphertext (128-, 192- or 256-bit key) under iv with
/// constant-time PKCS#7 unpadding, writing the plaintext to out and returning
/// its length. Fails with BadLength when key is not 16, 24 or 32 bytes, cipher
/// is empty or not a multiple of 16 bytes, or out is shorter than the
/// plaintext, and with BadTag when the PKCS#7 padding is invalid (wiping any
/// bytes written to out). Constant time in key, plaintext and padding validity.
/// O(n); allocates nothing.
export AesCbcDecrypt(key: []u8, iv: &[16]u8, cipher: []u8, out: mut []u8): BadLength|BadTag!int {
    if !AesValidKeyLen(key.Len()) || cipher.Len() < AesBlockBytes || cipher.Len() % AesBlockBytes != 0 {
        fail BadLength
    }
    last_off := cipher.Len() - AesBlockBytes
    // Refuse buffers shorter than the minimum possible plaintext length purely
    // from public lengths before touching key or ciphertext.
    if out.Len() < last_off {
        fail BadLength
    }
    var rk: [AesKeySchedBytes]u8 = [0; AesKeySchedBytes]
    var sk: [AesKeySchedBytes]u8 = [0; AesKeySchedBytes]
    nr := AesSchedule(key, mut rk, mut sk)
    // Decrypt every block unconditionally before checking PKCS#7 padding so
    // invalid padding takes identical O(n) work as valid ciphertext.
    var off := 0
    var c4: [AesQuadBlockBytes]u8 = [0; AesQuadBlockBytes]
    var d4: [AesQuadBlockBytes]u8 = [0; AesQuadBlockBytes]
    for off + AesQuadBlockBytes <= last_off {
        (mut c4[..]).CopyFrom(cipher[off..off + AesQuadBlockBytes])
        AesDecrypt4(sk[..], nr, c4[..], mut d4[..])
        for b in 0..4 {
            bo := off + AesBlockBytes * b
            if bo == 0 {
                for i in 0..AesBlockBytes {
                    out[i] = d4[i] ^ iv[i]
                }
            } else {
                for i in 0..AesBlockBytes {
                    out[bo + i] = d4[AesBlockBytes * b + i] ^ cipher[bo - AesBlockBytes + i]
                }
            }
        }
        off += AesQuadBlockBytes
    }
    var dec: [AesBlockBytes]u8 = [0; AesBlockBytes]
    for off < last_off {
        var cb: [AesBlockBytes]u8 = [0; AesBlockBytes]
        (mut cb[..]).CopyFrom(cipher[off..off + AesBlockBytes])
        dec = AesBlockDecrypt(sk[..], nr, &cb)
        if off == 0 {
            for i in 0..AesBlockBytes {
                out[i] = dec[i] ^ iv[i]
            }
        } else {
            for i in 0..AesBlockBytes {
                out[off + i] = dec[i] ^ cipher[off - AesBlockBytes + i]
            }
        }
        off += AesBlockBytes
    }
    var prev_last: [AesBlockBytes]u8 = if last_off == 0 { *iv } else { [0; AesBlockBytes] }
    if last_off > 0 {
        (mut prev_last[..]).CopyFrom(cipher[last_off - AesBlockBytes..last_off])
    }
    var c_last: [AesBlockBytes]u8 = [0; AesBlockBytes]
    (mut c_last[..]).CopyFrom(cipher[last_off..cipher.Len()])
    var p_last := AesBlockDecrypt(sk[..], nr, &c_last)
    for i in 0..AesBlockBytes {
        p_last[i] = p_last[i] ^ prev_last[i]
    }
    chk := Pkcs7Check(&p_last)
    // Check padding validity before comparing out.Len() against cipher.Len() -
    // chk.pad so invalid padding always reports BadTag (never leaking secret
    // pad bytes via BadLength) and wipes every byte written into out.
    if chk.ok == 0 {
        Wipe(mut out[0..last_off])
        Wipe(mut rk[..])
        Wipe(mut sk[..])
        Wipe(mut p_last[..])
        Wipe(mut d4[..])
        Wipe(mut dec[..])
        fail BadTag
    }
    plain_len := cipher.Len() - chk.pad
    if out.Len() < plain_len {
        Wipe(mut out[0..last_off])
        Wipe(mut rk[..])
        Wipe(mut sk[..])
        Wipe(mut p_last[..])
        Wipe(mut d4[..])
        Wipe(mut dec[..])
        fail BadLength
    }
    last_plain := AesBlockBytes - chk.pad
    if last_plain > 0 {
        (mut out[last_off..last_off + last_plain]).CopyFrom(p_last[0..last_plain])
    }
    Wipe(mut rk[..])
    Wipe(mut sk[..])
    Wipe(mut p_last[..])
    Wipe(mut d4[..])
    Wipe(mut dec[..])
    return plain_len
}

// AesCtrInc increments the rightmost counter_bits bits (1..128) of ctr
// big-endian modulo 2^counter_bits without affecting the left nonce bits.
AesCtrInc(ctr: mut [16]u8, counter_bits: int) {
    whole := counter_bits / 8
    rem := counter_bits % 8
    var carry: u32 = 1
    var i := 15
    for _ in 0..whole {
        s := u32(ctr[i]) + carry
        ctr[i] = Trunc[u8](s)
        carry = s >> 8
        i -= 1
    }
    if rem > 0 {
        mask := Trunc[u8]((u32(1) << Trunc[u32](rem)) - 1)
        lo := (u32(ctr[i] & mask) + carry) & u32(mask)
        ctr[i] = (ctr[i] & ~mask) | Trunc[u8](lo)
    }
}

/// Applies AES-CTR (NIST SP 800-38A / WebCrypto big-endian counter, 128-, 192-
/// or 256-bit key) to src into out. counter_bits (1..128) is the width in bits
/// of the rightmost big-endian counter portion of counter (pass 128 for a full
/// 128-bit counter, 64 for a 64-bit nonce + 64-bit counter). Fails with
/// BadLength when key is not 16, 24 or 32 bytes, counter_bits is outside
/// 1..128, out.Len() != src.Len(), or src requires more than 2^counter_bits
/// blocks. Constant time in key and data. O(n); allocates nothing.
export AesCtr(key: []u8, counter: &[16]u8, counter_bits: int, src: []u8, out: mut []u8): BadLength!void {
    if !AesValidKeyLen(key.Len()) || counter_bits < 1 || counter_bits > AesCtrMaxBits || out.Len() != src.Len() {
        fail BadLength
    }
    blocks := (src.Len() + AesBlockBytes - 1) / AesBlockBytes
    if counter_bits < AesCtrSafeShiftBits {
        max_blocks := 1 << counter_bits
        if blocks > max_blocks {
            fail BadLength
        }
    }
    if src.Len() == 0 {
        return
    }
    var rk: [AesKeySchedBytes]u8 = [0; AesKeySchedBytes]
    var sk: [AesKeySchedBytes]u8 = [0; AesKeySchedBytes]
    nr := AesSchedule(key, mut rk, mut sk)
    var ctr := *counter
    var in4: [AesQuadBlockBytes]u8 = [0; AesQuadBlockBytes]
    var ks4: [AesQuadBlockBytes]u8 = [0; AesQuadBlockBytes]
    var off := 0
    for off + AesQuadBlockBytes <= src.Len() {
        for b in 0..4 {
            (mut in4[AesBlockBytes * b..AesBlockBytes * b + AesBlockBytes]).CopyFrom(ctr[..])
            AesCtrInc(mut ctr, counter_bits)
        }
        if nr == Aes192Rounds || !kernel.AesEncryptBlocks(rk[0..AesBlockBytes * (nr + 1)], in4[..], mut ks4[..]) {
            AesEncrypt4(sk[..], nr, in4[..], mut ks4[..])
        }
        for i in 0..AesQuadBlockBytes {
            out[off + i] = src[off + i] ^ ks4[i]
        }
        off += AesQuadBlockBytes
    }
    for off < src.Len() {
        ks := AesModeBlockEnc(rk[..], sk[..], nr, &ctr)
        AesCtrInc(mut ctr, counter_bits)
        take := if src.Len() - off < AesBlockBytes { src.Len() - off } else { AesBlockBytes }
        for i in 0..take {
            out[off + i] = src[off + i] ^ ks[i]
        }
        off += take
    }
    Wipe(mut rk[..])
    Wipe(mut sk[..])
    Wipe(mut ks4[..])
}

// AesKwIv is RFC 3394 section 2.2.3.1's default initial value (0xA6 repeated).
const AesKwIv: [AesKwHalfBlockBytes]u8 = [0xA6; AesKwHalfBlockBytes]

/// Wraps plain using AES Key Wrap (RFC 3394, 128-, 192- or 256-bit kek),
/// writing plain.Len() + 8 bytes into out and returning that length. plain
/// must be at least 16 bytes and a multiple of 8 bytes. Fails with BadLength
/// when kek, plain or out has an invalid length. Constant time in kek and
/// plain. O(n); allocates nothing.
export AesKeyWrap(kek: []u8, plain: []u8, out: mut []u8): BadLength!int {
    if !AesValidKeyLen(kek.Len()) || plain.Len() < AesKwMinPlainBytes || plain.Len() % AesKwHalfBlockBytes != 0 ||
        out.Len() < plain.Len() + AesKwHalfBlockBytes {
        fail BadLength
    }
    n := plain.Len() / AesKwHalfBlockBytes
    var rk: [AesKeySchedBytes]u8 = [0; AesKeySchedBytes]
    var sk: [AesKeySchedBytes]u8 = [0; AesKeySchedBytes]
    nr := AesSchedule(kek, mut rk, mut sk)
    var a := AesKwIv
    (mut out[AesKwHalfBlockBytes..AesKwHalfBlockBytes + plain.Len()]).CopyFrom(plain)
    var blk: [AesBlockBytes]u8 = [0; AesBlockBytes]
    for j in 0..AesKwRounds {
        for i in 1..n + 1 {
            (mut blk[0..AesKwHalfBlockBytes]).CopyFrom(a[..])
            (mut blk[AesKwHalfBlockBytes..AesBlockBytes]).CopyFrom(out[AesKwHalfBlockBytes * i..AesKwHalfBlockBytes * i + AesKwHalfBlockBytes])
            b := AesModeBlockEnc(rk[..], sk[..], nr, &blk)
            t := Trunc[u64](n * j + i)
            msb := Be64(b[..], 0) ^ t
            PutBe64(mut a[..], 0, msb)
            (mut out[AesKwHalfBlockBytes * i..AesKwHalfBlockBytes * i + AesKwHalfBlockBytes]).CopyFrom(b[AesKwHalfBlockBytes..AesBlockBytes])
        }
    }
    (mut out[0..AesKwHalfBlockBytes]).CopyFrom(a[..])
    Wipe(mut rk[..])
    Wipe(mut sk[..])
    Wipe(mut blk[..])
    Wipe(mut a[..])
    return plain.Len() + AesKwHalfBlockBytes
}

/// Unwraps wrapped using AES Key Unwrap (RFC 3394, 128-, 192- or 256-bit kek),
/// writing wrapped.Len() - 8 bytes into out and returning that length. wrapped
/// must be at least 24 bytes and a multiple of 8 bytes. Fails with BadLength
/// on invalid lengths, and with BadTag (wiping out) when the integrity check
/// value does not equal 0xA6A6A6A6A6A6A6A6. Constant time in kek, wrapped and
/// integrity check. O(n); allocates nothing.
export AesKeyUnwrap(kek: []u8, wrapped: []u8, out: mut []u8): BadLength|BadTag!int {
    if !AesValidKeyLen(kek.Len()) || wrapped.Len() < AesKwMinWrappedBytes || wrapped.Len() % AesKwHalfBlockBytes != 0 ||
        out.Len() < wrapped.Len() - AesKwHalfBlockBytes {
        fail BadLength
    }
    plain_len := wrapped.Len() - AesKwHalfBlockBytes
    n := plain_len / AesKwHalfBlockBytes
    var rk: [AesKeySchedBytes]u8 = [0; AesKeySchedBytes]
    var sk: [AesKeySchedBytes]u8 = [0; AesKeySchedBytes]
    nr := AesSchedule(kek, mut rk, mut sk)
    var a: [AesKwHalfBlockBytes]u8 = [0; AesKwHalfBlockBytes]
    (mut a[..]).CopyFrom(wrapped[0..AesKwHalfBlockBytes])
    (mut out[0..plain_len]).CopyFrom(wrapped[AesKwHalfBlockBytes..wrapped.Len()])
    var blk: [AesBlockBytes]u8 = [0; AesBlockBytes]
    var j := AesKwRounds - 1
    for j >= 0 {
        var i := n
        for i >= 1 {
            t := Trunc[u64](n * j + i)
            msb := Be64(a[..], 0) ^ t
            PutBe64(mut blk[..], 0, msb)
            (mut blk[AesKwHalfBlockBytes..AesBlockBytes]).CopyFrom(out[AesKwHalfBlockBytes * (i - 1)..AesKwHalfBlockBytes * i])
            b := AesBlockDecrypt(sk[..], nr, &blk)
            (mut a[..]).CopyFrom(b[0..AesKwHalfBlockBytes])
            (mut out[AesKwHalfBlockBytes * (i - 1)..AesKwHalfBlockBytes * i]).CopyFrom(b[AesKwHalfBlockBytes..AesBlockBytes])
            i -= 1
        }
        j -= 1
    }
    ok := Equal(a[..], AesKwIv[..])
    Wipe(mut rk[..])
    Wipe(mut sk[..])
    Wipe(mut blk[..])
    Wipe(mut a[..])
    if !ok {
        Wipe(mut out[0..plain_len])
        fail BadTag
    }
    return plain_len
}
