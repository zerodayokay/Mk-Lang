// Why: archive readers on other platforms must agree about complete
// records, partial blocks and wrapped key material.
// What: check fixed block and tag outputs and their inverse operations.
// How: compare with public vectors in the standard library tests. No
// test settings are applied to pack's actual storage format.

import std.crypto
import std.encoding

Blocks(a: &Arena): Error!void {
    key := try Block(a, BlockKey)
    input := try Block(a, PlainBlock)
    var aes := try crypto.Aes.New(&key)
    defer aes.Wipe()
    enc := try aes.Encrypt(&input)
    try Expect(a, &enc, CipherBlock)
    dec := try aes.Decrypt(&enc)
    if !crypto.Equal(&input, &dec) { fail Mismatch }

    msg := b"The quick brown fox jumps over the lazy dog"
    iv := try Block(a, CbcIv)
    var packed: [64]u8 = [0; 64]
    var plain: [64]u8 = [0; 64]
    n := try crypto.AesCbcEncrypt(&key, &iv, msg, mut packed)
    try Expect(a, packed[..n], CbcText)
    size := try crypto.AesCbcDecrypt(&key, &iv, packed[..n], mut plain)
    if !crypto.Equal(msg, plain[..size]) { fail Mismatch }

    counter := try Block(a, Counter)
    try crypto.AesCtr(&key, &counter, 128, msg, mut packed[..msg.Len()])
    try Expect(a, packed[..msg.Len()], CtrText)

    // RFC 3394 section 4.1.
    content := try Block(a, WrappedInput)
    wrapped := try crypto.AesKeyWrap(&iv, &content, mut packed)
    try Expect(a, packed[..wrapped], WrappedResult)
    recovered := try crypto.AesKeyUnwrap(&iv, packed[..wrapped], mut plain)
    if !crypto.Equal(&content, plain[..recovered]) { fail Mismatch }
}

Tags(a: &Arena, h: &Heap, io: Io): Error!void {
    // Compare two records using the same prepared HMAC key.
    key := b"public compatibility check"
    var state := crypto.HmacState.New(crypto.HashKind.Sha256, key)
    defer state.Wipe()
    records := [b"chapter one", b"chapter two"]
    var tag: [32]u8 = [0; 32]
    defer crypto.Wipe(mut tag)
    for record in records {
        state.Write(record[..8])
        state.Write(record[8..])
        n := try state.Sum(mut tag)
        expected := crypto.Hmac256(key, record)
        if !crypto.Equal(tag[..n], &expected) { fail Mismatch }
        state.Reset()
    }

    // Fixed interoperability inputs. These are test costs only.
    try crypto.Pbkdf2(crypto.HashKind.Sha256, b"password", b"salt", 2, mut tag)
    try Expect(a, &tag, "ae4d0c95af6b46d32d0adff928f06dd02a303f8ef3c251dfd6e2d85a95474c43")
    // RFC 9106 section 5.3, including its secret and associated data.
    cost := crypto.Argon2Cost(memory: 32, passes: 3, lanes: 4)
    password: [32]u8 = [1; 32]
    salt: [16]u8 = [2; 16]
    secret: [8]u8 = [3; 8]
    ad: [12]u8 = [4; 12]
    try crypto.Argon2idAsync(h, io, cost, &password, &salt, &secret, &ad, mut tag)
    try Expect(a, &tag, "0d640df58d78766c08c037a34a8b53c9d01ef0452d75b65eb52520e96b01e659")
    ok := try crypto.Argon2idVerifyAsync(h, io, cost, &password, &salt, &secret, &ad, &tag)
    if !ok { fail Mismatch }
    var direct: [32]u8 = [0; 32]
    defer crypto.Wipe(mut direct)
    try crypto.Argon2id(h, cost, &password, &salt, &secret, &ad, mut direct)
    if !crypto.Equal(&direct, &tag) { fail Mismatch }
    if !(try crypto.Argon2idVerify(h, cost, &password, &salt, &secret, &ad, &tag)) { fail Mismatch }
    // Refused parameters must leave the previous tag intact.
    invalid := crypto.Argon2Cost(memory: 32, passes: 0, lanes: 4)
    crypto.Argon2id(h, invalid, &password, &salt, &secret, &ad, mut direct) else e {
        match e {
            crypto.BadCost {
                if !crypto.Equal(&direct, &tag) { fail Mismatch }
                return
            }
            _ { fail e }
        }
    }
    fail Mismatch
}

/// The two fixed records in RFC 8439 §2.3.2 and RFC 9001 Appendix A.1.
/// These settings are used only for compatibility checks.
Streams(a: &Arena): Error!void {
    var key: [32]u8 = [0; 32]
    for i in 0..32 { key[i] = Trunc[u8](i) }
    nonce: [12]u8 = [0, 0, 0, 9, 0, 0, 0, 74, 0, 0, 0, 0]
    block := crypto.ChaCha20Block(&key, 1, &nonce)
    try Expect(a, block[..32], "10f1e7e4d13b5915500fdd1fa32071c4c7d1f4c733c068030422aa9ac3d46c4e")
    try Expect(a, block[32..], "d2826446079faa0914c2d705d98b02a2b5129cd1de164eb9cbd083e8a2503c4e")
    salt := try encoding.HexDecode(a, "38762cf7f55934b34d179ae6a4c80cadccbb7f0a")
    id := try encoding.HexDecode(a, "8394c8f03e515708")
    var initial := crypto.HkdfExtract(salt, id, crypto.HashKind.Sha256)
    defer initial.Wipe()
    var output: [32]u8 = [0; 32]
    defer crypto.Wipe(mut output)
    try crypto.HkdfExpandLabel(&initial, "client in", b"", mut output)
    try Expect(a, &output, "c00cf151ca5be075ed0ebfb5c80323c42d6b7db67881289af4008f1f6c357aea")
}
