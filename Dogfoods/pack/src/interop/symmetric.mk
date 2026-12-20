// Why: archive readers on other platforms must agree about complete
// records, partial blocks and wrapped key material.
// What: check fixed block and tag outputs and their inverse operations.
// How: compare with public vectors in the standard library tests. No
// test settings are applied to pack's actual storage format.

import std.crypto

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
}
