// Why: WebCrypto primitives and non-blocking Argon2id must match RFC/NIST test
// vectors bit-for-bit, reject tampered inputs in constant time, and never
// stall scheduler carriers during memory-hard password hashing.
//
// What: tests for Argon2idAsync/Argon2idVerifyAsync, HmacState, Pbkdf2,
// Aes.Decrypt, AesCbcEncrypt/Decrypt, AesCtr, AesKeyWrap/Unwrap, EcP384Secret/
// EcdhP384/EcdsaP384Sign/Verify, and RsaPrivate/RsaOaep*/RsaPssSign/
// RsaPkcs1v15Sign.
//
// How: checks exact NIST SP 800-38A, RFC 3394, RFC 4231, RFC 6979, RFC 8017
// and Go crypto/* verified test vectors plus roundtrip and tamper cases.

import std.hash

HexNib(c: u8): u8 {
    if c >= b'0' && c <= b'9' {
        return c - b'0'
    }
    if c >= b'a' && c <= b'f' {
        return c - b'a' + 10
    }
    return c - b'A' + 10
}

Unhex(s: str, out: mut []u8): int {
    b := s.AsBytes()
    n := b.Len() / 2
    for i in 0..n {
        out[i] = (HexNib(b[2 * i]) << 4) | HexNib(b[2 * i + 1])
    }
    return n
}

test "Argon2idAsync and Argon2idVerifyAsync match sync and honor cancellation" (sys: &System) {
    cost := Argon2Cost(memory: 32, passes: 3, lanes: 4)
    var pw: [32]u8 = [1; 32]
    var salt: [16]u8 = [2; 16]
    var sec: [8]u8 = [3; 8]
    var ad: [12]u8 = [4; 12]
    var sync_tag: [32]u8 = [0; 32]
    var async_tag: [32]u8 = [0; 32]
    Argon2id(sys.heap, cost, pw[..], salt[..], sec[..], ad[..], mut sync_tag[..]).Must()
    Argon2idAsync(sys.heap, sys.io, cost, pw[..], salt[..], sec[..], ad[..], mut async_tag[..]).Must()
    Assert(Equal(sync_tag[..], async_tag[..]))
    Assert(Argon2idVerifyAsync(sys.heap, sys.io, cost, pw[..], salt[..], sec[..], ad[..], async_tag[..]).Must())
    async_tag[0] ^= 1
    Assert(!Argon2idVerifyAsync(sys.heap, sys.io, cost, pw[..], salt[..], sec[..], ad[..], async_tag[..]).Must())
    // Pre-cancelled scope cancels before entering pool work.
    var canceled := false
    scope sc := sys.io.Scope() {
        sc.Cancel()
        Argon2idAsync(sys.heap, sys.io, cost, pw[..], salt[..], sec[..], ad[..], mut async_tag[..]) else e {
            match e {
                Canceled { canceled = true }
                _ {}
            }
        }
    }
    Assert(canceled)
}

test "HmacState streaming matches Hmac256, Hmac384 and Hmac512 across chunking and Reset" {
    msg := "The quick brown fox jumps over the lazy dog, streaming across multiple HMAC chunks!"
    var long_key: [140]u8 = [0xAA; 140]
    for key in ["Jefe".AsBytes(), long_key[..]] {
        for h in [HashKind.Sha256, HashKind.Sha384, HashKind.Sha512] {
            var st := HmacState.New(h, key)
            mb := msg.AsBytes()
            st.Write(mb[0..7])
            st.Write(mb[7..29])
            st.Write(mb[29..mb.Len()])
            var got: [64]u8 = [0; 64]
            n := st.Sum(mut got[..]).Must()
            var got2: [64]u8 = [0; 64]
            Assert(st.Sum(mut got2[..]).Must() == n)
            Assert(Equal(got[0..n], got2[0..n]))
            match h {
                .Sha256 {
                    w := Hmac256(key, mb)
                    Assert(n == 32 && Equal(got[0..32], w[..]))
                }
                .Sha384 {
                    w := Hmac384(key, mb)
                    Assert(n == 48 && Equal(got[0..48], w[..]))
                }
                .Sha512 {
                    w := Hmac512(key, mb)
                    Assert(n == 64 && Equal(got[0..64], w[..]))
                }
            }
            st.Reset()
            st.Write("second".AsBytes())
            n2 := st.Sum(mut got[..]).Must()
            match h {
                .Sha256 {
                    w := Hmac256(key, "second".AsBytes())
                    Assert(Equal(got[0..n2], w[..]))
                }
                .Sha384 {
                    w := Hmac384(key, "second".AsBytes())
                    Assert(Equal(got[0..n2], w[..]))
                }
                .Sha512 {
                    w := Hmac512(key, "second".AsBytes())
                    Assert(Equal(got[0..n2], w[..]))
                }
            }
            st.Wipe()
        }
    }
}

test "Pbkdf2 matches RFC 6070 / Go SHA-256, SHA-384 and SHA-512 vectors" {
    var out: [64]u8 = [0; 64]
    var want: [64]u8 = [0; 64]
    Pbkdf2(HashKind.Sha256, "password".AsBytes(), "salt".AsBytes(), 1, mut out[0..32]).Must()
    _ = Unhex("120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b", mut want[..])
    Assert(Equal(out[0..32], want[0..32]))

    Pbkdf2(HashKind.Sha256, "password".AsBytes(), "salt".AsBytes(), 2, mut out[0..32]).Must()
    _ = Unhex("ae4d0c95af6b46d32d0adff928f06dd02a303f8ef3c251dfd6e2d85a95474c43", mut want[..])
    Assert(Equal(out[0..32], want[0..32]))

    Pbkdf2(HashKind.Sha256, "password".AsBytes(), "salt".AsBytes(), 4096, mut out[0..40]).Must()
    _ = Unhex("c5e478d59288c841aa530db6845c4c8d962893a001ce4e11a4963873aa98134af7ad98c1b458ce3f", mut want[..])
    Assert(Equal(out[0..40], want[0..40]))

    Pbkdf2(HashKind.Sha384, "password".AsBytes(), "salt".AsBytes(), 2, mut out[0..48]).Must()
    _ = Unhex("54f775c6d790f21930459162fc535dbf04a939185127016a04176a0730c6f1f4fb48832ad1261baadd2cedd50814b1c8", mut want[..])
    Assert(Equal(out[0..48], want[0..48]))

    Pbkdf2(HashKind.Sha512, "password".AsBytes(), "salt".AsBytes(), 2, mut out[0..64]).Must()
    _ = Unhex("e1d9c16aa681708a45f5c7c4e215ceb66e011a2e9f0040713f18aefdb866d53cf76cab2868a39b9f7840edce4fef5a82be67335c77a6068e04112754f27ccf4e", mut want[..])
    Assert(Equal(out[0..64], want[0..64]))

    var bad_cost := false
    Pbkdf2(HashKind.Sha256, "p".AsBytes(), "s".AsBytes(), 0, mut out[0..16]) else e {
        match e {
            BadCost { bad_cost = true }
            _ {}
        }
    }
    Assert(bad_cost)
}

test "Aes.Decrypt, AesCbc, AesCtr and AesKeyWrap match FIPS 197, NIST SP 800-38A and RFC 3394" {
    // FIPS 197 Appendix B AES-128 block roundtrip.
    var k128: [16]u8 = [0; 16]
    _ = Unhex("2b7e151628aed2a6abf7158809cf4f3c", mut k128[..])
    var pblk: [16]u8 = [0; 16]
    _ = Unhex("3243f6a8885a308d313198a2e0370734", mut pblk[..])
    var cwant: [16]u8 = [0; 16]
    _ = Unhex("3925841d02dc09fbdc118597196a0b32", mut cwant[..])
    var aes128 := Aes.New(k128[..]).Must()
    enc := aes128.Encrypt(&pblk).Must()
    Assert(Equal(enc[..], cwant[..]))
    dec := aes128.Decrypt(&enc).Must()
    Assert(Equal(dec[..], pblk[..]))
    aes128.Wipe()

    // AES-128-CBC PKCS#7 exact vector + tamper rejection.
    var iv: [16]u8 = [0; 16]
    _ = Unhex("000102030405060708090a0b0c0d0e0f", mut iv[..])
    msg := "The quick brown fox jumps over the lazy dog"
    var ct: [64]u8 = [0; 64]
    clen := AesCbcEncrypt(k128[..], &iv, msg.AsBytes(), mut ct[..]).Must()
    Assert(clen == 48)
    var want_cbc: [48]u8 = [0; 48]
    _ = Unhex("bd13204f67d8167f20211c99b0a7cc0506d5c703eafb01a7d0473b5cc999aaa24dc316ca580592ee0001df0bdbf4d33a", mut want_cbc[..])
    Assert(Equal(ct[0..48], want_cbc[..]))
    var pt: [64]u8 = [0; 64]
    plen := AesCbcDecrypt(k128[..], &iv, ct[0..clen], mut pt[..]).Must()
    Assert(plen == msg.Len() && Equal(pt[0..plen], msg.AsBytes()))
    // Flip a padding-affecting byte -> BadTag.
    ct[47] ^= 1
    var bad_pad := false
    _ = AesCbcDecrypt(k128[..], &iv, ct[0..clen], mut pt[..]) else e {
        match e {
            BadTag { bad_pad = true }
            _ {}
        }
        0
    }
    Assert(bad_pad)
    // Empty plaintext CBC roundtrip (16-byte block of 0x10 padding).
    var empty: [0]u8 = [0; 0]
    eclen := AesCbcEncrypt(k128[..], &iv, empty[..], mut ct[..]).Must()
    Assert(eclen == 16)
    Assert(AesCbcDecrypt(k128[..], &iv, ct[0..eclen], mut pt[..]).Must() == 0)

    // AES-128-CTR exact vector + roundtrip across 64-byte multi-block boundary.
    var ctr_iv: [16]u8 = [0; 16]
    _ = Unhex("f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff", mut ctr_iv[..])
    var ctr_out: [43]u8 = [0; 43]
    AesCtr(k128[..], &ctr_iv, 128, msg.AsBytes(), mut ctr_out[..]).Must()
    var want_ctr: [43]u8 = [0; 43]
    _ = Unhex("b8e4ba53e91515d399f2740785e9cfc45044041c0d063c136b8018a1992253da0249e31419f34e6fdadbaf", mut want_ctr[..])
    Assert(Equal(ctr_out[..], want_ctr[..]))
    var ctr_back: [43]u8 = [0; 43]
    AesCtr(k128[..], &ctr_iv, 128, ctr_out[..], mut ctr_back[..]).Must()
    Assert(Equal(ctr_back[..], msg.AsBytes()))

    // RFC 3394 section 4.1: 128-bit KEK wrapping 128-bit key data.
    var kek128: [16]u8 = [0; 16]
    _ = Unhex("000102030405060708090A0B0C0D0E0F", mut kek128[..])
    var kd128: [16]u8 = [0; 16]
    _ = Unhex("00112233445566778899AABBCCDDEEFF", mut kd128[..])
    var w128: [24]u8 = [0; 24]
    Assert(AesKeyWrap(kek128[..], kd128[..], mut w128[..]).Must() == 24)
    var want_kw128: [24]u8 = [0; 24]
    _ = Unhex("1FA68B0A8112B447AEF34BD8FB5A7B829D3E862371D2CFE5", mut want_kw128[..])
    Assert(Equal(w128[..], want_kw128[..]))
    var uw128: [16]u8 = [0; 16]
    Assert(AesKeyUnwrap(kek128[..], w128[..], mut uw128[..]).Must() == 16)
    Assert(Equal(uw128[..], kd128[..]))

    // RFC 3394 section 4.6: 256-bit KEK wrapping 256-bit key data.
    var kek256: [32]u8 = [0; 32]
    _ = Unhex("000102030405060708090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F", mut kek256[..])
    var kd256: [32]u8 = [0; 32]
    _ = Unhex("00112233445566778899AABBCCDDEEFF000102030405060708090A0B0C0D0E0F", mut kd256[..])
    var w256: [40]u8 = [0; 40]
    Assert(AesKeyWrap(kek256[..], kd256[..], mut w256[..]).Must() == 40)
    var want_kw256: [40]u8 = [0; 40]
    _ = Unhex("28C9F404C4B810F4CBCCB35CFB87F8263F5786E2D80ED326CBC7F0E71A99F43BFB988B9B7A02DD21", mut want_kw256[..])
    Assert(Equal(w256[..], want_kw256[..]))
    var uw256: [32]u8 = [0; 32]
    Assert(AesKeyUnwrap(kek256[..], w256[..], mut uw256[..]).Must() == 32)
    Assert(Equal(uw256[..], kd256[..]))
    // Tampered wrapped key fails with BadTag and wipes out.
    w256[0] ^= 0x80
    var kw_bad := false
    _ = AesKeyUnwrap(kek256[..], w256[..], mut uw256[..]) else e {
        match e {
            BadTag { kw_bad = true }
            _ {}
        }
        0
    }
    Assert(kw_bad)
    var zeros32: [32]u8 = [0; 32]
    Assert(Equal(uw256[..], zeros32[..]))
}

test "P-384 ECDH and ECDSA sign/verify match RFC 6979 and Go elliptic.P384" (sys: &System) {
    // RFC 6979 Appendix A.2.6 (P-384, SHA-384, "sample").
    var da: [48]u8 = [0; 48]
    _ = Unhex("6b9d3dad2e1b8c1c05b19875b6659f4de23c3b667bf297ba9aa47740787137d896d5724e4c70a825f872c9ea60d2edf5", mut da[..])
    var sa := EcP384Secret.FromBytes(da[..]).Must()
    var pub_a: [97]u8 = [0; 97]
    Assert(sa.Public(mut pub_a[..]).Must() == 97)
    var want_pub_a: [97]u8 = [0; 97]
    _ = Unhex("04ec3a4e415b4e19a4568618029f427fa5da9a8bc4ae92e02e06aae5286b300c64def8f0ea9055866064a254515480bc138015d9b72d7d57244ea8ef9ac0c621896708a59367f9dfb9f54ca84b3f1c9db1288b231c3ae0d4fe7344fd2533264720", mut want_pub_a[..])
    Assert(Equal(pub_a[..], want_pub_a[..]))

    digest := hash.Sha384("sample".AsBytes())
    var sig_fixed: [96]u8 = [0; 96]
    Assert(EcdsaP384Sign(&sa, digest[..], SigFormat.Fixed, mut sig_fixed[..]).Must() == 96)
    var want_rs: [96]u8 = [0; 96]
    _ = Unhex("94edbb92a5ecb8aad4736e56c691916b3f88140666ce9fa73d64c4ea95ad133c81a648152e44acf96e36dd1e80fabe4699ef4aeb15f178cea1fe40db2603138f130e740a19624526203b6351d0a3a94fa329c145786e679e7b82c71a38628ac8", mut want_rs[..])
    Assert(Equal(sig_fixed[..], want_rs[..]))
    Assert(EcdsaP384Verify(pub_a[..], digest[..], SigFormat.Fixed, sig_fixed[..]))
    var sig_der: [110]u8 = [0; 110]
    dlen := EcdsaP384Sign(&sa, digest[..], SigFormat.Der, mut sig_der[..]).Must()
    Assert(EcdsaP384Verify(pub_a[..], digest[..], SigFormat.Der, sig_der[0..dlen]))
    sig_fixed[0] ^= 1
    Assert(!EcdsaP384Verify(pub_a[..], digest[..], SigFormat.Fixed, sig_fixed[..]))

    // Generated keypair ECDH symmetry.
    var sb := EcP384Secret.Generate(sys.io).Must()
    var pub_b: [97]u8 = [0; 97]
    Assert(sb.Public(mut pub_b[..]).Must() == 97)
    var sh1: [48]u8 = [0; 48]
    var sh2: [48]u8 = [0; 48]
    EcdhP384(&sa, pub_b[..], mut sh1[..]).Must()
    EcdhP384(&sb, pub_a[..], mut sh2[..]).Must()
    Assert(Equal(sh1[..], sh2[..]))
    sa.Wipe()
    sb.Wipe()
    var wiped_err := false
    EcdhP384(&sa, pub_b[..], mut sh1[..]) else e {
        match e {
            BadKey { wiped_err = true }
            _ {}
        }
    }
    Assert(wiped_err)
}

test "RsaPrivate OAEP, PSS and PKCS#1 v1.5 match Go crypto/rsa and reject tampering" (sys: &System) {
    var nb: [256]u8 = [0; 256]
    var db: [256]u8 = [0; 256]
    _ = Unhex("beae7611b7f1933e27fb08eedc46a0911f5cb7cdc7b301727c3bd7789cce125d5d7a4ad3649ad394a4e0600be53a99eec58198f940aa6245caf76225ca7ba126bc503d952f4d11e69ec255ad0a3c97db4ce1957797d7a3739f62b7dbd5c565952b1b852eb83e2f8eeb3625f0a8388e4d4a677d6eee920e2928541903514d519a7d67a29e38fb32937fe2d09cbb46c18137bb01e6c465404b0ff0b164cdda5468a905cc4a1a21dd936f675ae5a8d354af7f91bed57ee1dd7ff0ab8fe102e00089dd6857df6e6f0b32be0bc0cbad9b22c27f34507b691a9cf3d4d5f8e58f46257012aa5f873c304336386ef68d3f257fb93546161ffc24aa68709ee96cf7814041", mut nb[..])
    _ = Unhex("27f00585bf87a705e13cd889a2f45e04175405a1619ed20247180790d912e650ccd7e4dd32d8a4d120d967f485de08c8b47068f867bd6818e3227e5998f7dcf06e87c5e63dc28029d3fdb3112bb0364435ed97af354bf28db087ee276ab64e08f8beea5db7343b24cd8a095746fc957d85c47846a84c4a0fffc4e17a4ae88d5b17e0c7f0c81bc5be8b30fc7e1581cc79aca320a74b220f2351835ca0b92983e89468a2041466d7d02ccd08e5d7edcaf9c353a6cdf21c230b78653106fcfefa11d16375c05415c47e66209c495209d89d15188ed7b4e9d4afcaab0fa8993fcae4d02240a08bdd132e814c24b9a78f4305cd34ef322d1b8977a2ed41442303555b", mut db[..])
    var priv := RsaPrivate.New(nb[..], 65537, db[..]).Must()
    pub := priv.Public().Must()

    // PKCS#1 v1.5 SHA-256 exact match against Go rsa.SignPKCS1v15 + verify.
    d256 := hash.Sha256("hello rsa".AsBytes())
    var sig: [256]u8 = [0; 256]
    Assert(RsaPkcs1v15Sign(&priv, HashKind.Sha256, d256[..], mut sig[..]).Must() == 256)
    var want_sig15: [256]u8 = [0; 256]
    _ = Unhex("0f87d34c6fded7b8de0f135d738a3679b289e639f80a0438f80595831b6b4264040efd29622d916766c3b0257b7fe6bd0f360cd9b91366b01d2462e3b1d997aea7a4f7966a4505581899f33b3be923e6d5286ddd29514eda121d262237420d2842a490f1d2443bf453bf1e50019ddbcaf91fc870e82414e4a56eaf9e7a61f5411ed1b7952799302909501d39bc606b459f2c43ba7df7cf296c1b827e55a6af43573826209cbc6e05cdaf7cde09164c8ead07a2a269488bf6ee1a1d08c255e7451458f69a7b1d3d3b9bea810499d7ed154f18671b4460affd47ba93606b631ba63d7eb2672c0a680c4a5d2babf60b55af44971991a38888a1084ffa10a59a3b4e", mut want_sig15[..])
    Assert(Equal(sig[..], want_sig15[..]))
    Assert(RsaVerifyPkcs1(&pub, HashKind.Sha256, d256[..], sig[..]))
    sig[10] ^= 1
    Assert(!RsaVerifyPkcs1(&pub, HashKind.Sha256, d256[..], sig[..]))

    // RSA-PSS SHA-256 and SHA-384 sign + verify.
    Assert(RsaPssSign(sys.io, &priv, HashKind.Sha256, d256[..], mut sig[..]).Must() == 256)
    Assert(RsaVerifyPss(&pub, HashKind.Sha256, d256[..], sig[..]))
    sig[0] ^= 1
    Assert(!RsaVerifyPss(&pub, HashKind.Sha256, d256[..], sig[..]))
    d384 := hash.Sha384("hello rsa pss".AsBytes())
    Assert(RsaPssSign(sys.io, &priv, HashKind.Sha384, d384[..], mut sig[..]).Must() == 256)
    Assert(RsaVerifyPss(&pub, HashKind.Sha384, d384[..], sig[..]))

    // RSA-OAEP SHA-256 encrypt + decrypt with label + wrong label / tamper rejection.
    var ct: [256]u8 = [0; 256]
    var pt: [256]u8 = [0; 256]
    secret_msg := "WebCrypto OAEP secret payload"
    label := "app-context-v1"
    Assert(RsaOaepEncrypt(sys.io, &pub, HashKind.Sha256, label.AsBytes(), secret_msg.AsBytes(), mut ct[..]).Must() == 256)
    n := RsaOaepDecrypt(&priv, HashKind.Sha256, label.AsBytes(), ct[..], mut pt[..]).Must()
    Assert(n == secret_msg.Len() && Equal(pt[0..n], secret_msg.AsBytes()))
    // Wrong label -> BadTag.
    var wrong_lbl := false
    _ = RsaOaepDecrypt(&priv, HashKind.Sha256, "wrong".AsBytes(), ct[..], mut pt[..]) else e {
        match e {
            BadTag { wrong_lbl = true }
            _ {}
        }
        0
    }
    Assert(wrong_lbl)
    // Tampered ciphertext -> BadTag.
    ct[128] ^= 0x04
    var tampered := false
    _ = RsaOaepDecrypt(&priv, HashKind.Sha256, label.AsBytes(), ct[..], mut pt[..]) else e {
        match e {
            BadTag { tampered = true }
            _ {}
        }
        0
    }
    Assert(tampered)
    priv.Wipe()
    var wiped := false
    _ = RsaPkcs1v15Sign(&priv, HashKind.Sha256, d256[..], mut sig[..]) else e {
        match e {
            BadKey { wiped = true }
            _ {}
        }
        0
    }
    Assert(wiped)

    // Degenerate private exponent d == 1 (with or without leading zeros) must fail BadKey.
    var d_one: [1]u8 = [1]
    var bad_d1 := false
    _ = RsaPrivate.New(nb[..], 65537, d_one[..]) else e {
        match e {
            BadKey { bad_d1 = true }
            _ {}
        }
        RsaPrivate(n: [0; 1024], d: [0; 1024], e: 0, k: 0)
    }
    Assert(bad_d1)
    var d_zero_one: [4]u8 = [0, 0, 0, 1]
    var bad_d01 := false
    _ = RsaPrivate.New(nb[..], 65537, d_zero_one[..]) else e {
        match e {
            BadKey { bad_d01 = true }
            _ {}
        }
        RsaPrivate(n: [0; 1024], d: [0; 1024], e: 0, k: 0)
    }
    Assert(bad_d01)
}

test "AesCbcDecrypt rejects bad padding into short output with BadTag and wipes output" {
    var key: [16]u8 = [0x42; 16]
    var iv: [16]u8 = [0x11; 16]
    var plain: [24]u8 = [0x5A; 24]
    var ct: [32]u8 = [0; 32]
    Assert(AesCbcEncrypt(key[..], &iv, plain[..], mut ct[..]).Must() == 32)
    // Short output (16 == cipher.Len() - 16) with valid padding must fail BadLength and wipe out.
    var short_out: [16]u8 = [0xCC; 16]
    var got_badlen := false
    _ = AesCbcDecrypt(key[..], &iv, ct[..], mut short_out[..]) else e {
        match e {
            BadLength { got_badlen = true }
            _ {}
        }
        0
    }
    Assert(got_badlen)
    for b in short_out {
        Assert(b == 0)
    }
    // Corrupt last ciphertext byte so PKCS#7 padding is invalid; into the same 16-byte
    // short output it MUST fail BadTag (not BadLength) and wipe every byte of short_out.
    ct[31] ^= 0x01
    for i in 0..16 {
        short_out[i] = 0xDD
    }
    var got_badtag := false
    _ = AesCbcDecrypt(key[..], &iv, ct[..], mut short_out[..]) else e {
        match e {
            BadTag { got_badtag = true }
            _ {}
        }
        0
    }
    Assert(got_badtag)
    for b in short_out {
        Assert(b == 0)
    }
}
