// Why: WebCrypto and key derivation protocols require PBKDF2-HMAC over
// SHA-256, SHA-384 and SHA-512 with precomputed HMAC key states.
//
// What: Pbkdf2.
//
// How: RFC 2898 section 5.2 / RFC 8018 section 5.2 over hmac.mk's precomputed
// Hmac256Key, Hmac384Key and Hmac512Key so each iteration pays only one inner
// and one outer compression instead of re-hashing the key pads. Constant time
// in password and derived key; wipes stack working buffers before returning.

const Pbkdf2Sha256Len: int = 32
const Pbkdf2Sha384Len: int = 48
const Pbkdf2Sha512Len: int = 64
const Pbkdf2CounterBytes: int = 4
const Pbkdf2MaxBlocks: int = 0xFFFFFFFF

// Pbkdf2Block256 computes one 32-byte PBKDF2 with HMAC and SHA-256 block T_i into t.
Pbkdf2Block256(
    k: &Hmac256Key,
    salt: []u8,
    block_idx: u32,
    iterations: int,
    t: mut [Pbkdf2Sha256Len]u8,
) {
    var ctr: [Pbkdf2CounterBytes]u8 = [0; Pbkdf2CounterBytes]
    PutBe32(mut ctr, 0, block_idx)
    var s := k.inner
    s.Bytes(salt)
    s.Bytes(&ctr)
    var u := k.Finish(&s)
    *t = u
    for _ in 1..iterations {
        var s2 := k.inner
        s2.Bytes(&u)
        u = k.Finish(&s2)
        for j in 0..Pbkdf2Sha256Len {
            t[j] = t[j] ^ u[j]
        }
    }
    Wipe(mut u)
}

// Pbkdf2Block384 computes one 48-byte PBKDF2 with HMAC and SHA-384 block T_i into t.
Pbkdf2Block384(
    k: &Hmac384Key,
    salt: []u8,
    block_idx: u32,
    iterations: int,
    t: mut [Pbkdf2Sha384Len]u8,
) {
    var ctr: [Pbkdf2CounterBytes]u8 = [0; Pbkdf2CounterBytes]
    PutBe32(mut ctr, 0, block_idx)
    var s := k.inner
    s.Bytes(salt)
    s.Bytes(&ctr)
    var u := k.Finish(&s)
    *t = u
    for _ in 1..iterations {
        var s2 := k.inner
        s2.Bytes(&u)
        u = k.Finish(&s2)
        for j in 0..Pbkdf2Sha384Len {
            t[j] = t[j] ^ u[j]
        }
    }
    Wipe(mut u)
}

// Pbkdf2Block512 computes one 64-byte PBKDF2 with HMAC and SHA-512 block T_i into t.
Pbkdf2Block512(
    k: &Hmac512Key,
    salt: []u8,
    block_idx: u32,
    iterations: int,
    t: mut [Pbkdf2Sha512Len]u8,
) {
    var ctr: [Pbkdf2CounterBytes]u8 = [0; Pbkdf2CounterBytes]
    PutBe32(mut ctr, 0, block_idx)
    var s := k.inner
    s.Bytes(salt)
    s.Bytes(&ctr)
    var u := k.Finish(&s)
    *t = u
    for _ in 1..iterations {
        var s2 := k.inner
        s2.Bytes(&u)
        u = k.Finish(&s2)
        for j in 0..Pbkdf2Sha512Len {
            t[j] = t[j] ^ u[j]
        }
    }
    Wipe(mut u)
}

/// Derives out.Len() key bytes from password and salt using PBKDF2-HMAC
/// (RFC 2898 / RFC 8018 section 5.2) with hash h and iterations rounds. Fails
/// with BadCost when iterations < 1, and with BadLength when out is empty or
/// exceeds (2^32 - 1) * HashLen(h) bytes. Constant time in password and
/// derived key (depends only on public lengths and iterations). O(blocks *
/// iterations); allocates nothing.
export Pbkdf2(
    h: HashKind,
    password: []u8,
    salt: []u8,
    iterations: int,
    out: mut []u8,
): BadLength|BadCost!void {
    if iterations < 1 {
        fail BadCost
    }
    hl := HashLen(h)
    n := out.Len()
    if n <= 0 {
        fail BadLength
    }
    blocks := (n + hl - 1) / hl
    if blocks > Pbkdf2MaxBlocks {
        fail BadLength
    }
    match h {
        .Sha256 {
            k := Hmac256Key.New(password)
            var t: [Pbkdf2Sha256Len]u8 = [0; Pbkdf2Sha256Len]
            var off := 0
            for b in 1..blocks + 1 {
                Pbkdf2Block256(&k, salt, Trunc[u32](b), iterations, mut t)
                take := if n - off < Pbkdf2Sha256Len { n - off } else { Pbkdf2Sha256Len }
                (mut out[off..off + take]).CopyFrom(t[0..take])
                off += take
            }
            Wipe(mut t)
        }
        .Sha384 {
            k := Hmac384Key.New(password)
            var t: [Pbkdf2Sha384Len]u8 = [0; Pbkdf2Sha384Len]
            var off := 0
            for b in 1..blocks + 1 {
                Pbkdf2Block384(&k, salt, Trunc[u32](b), iterations, mut t)
                take := if n - off < Pbkdf2Sha384Len { n - off } else { Pbkdf2Sha384Len }
                (mut out[off..off + take]).CopyFrom(t[0..take])
                off += take
            }
            Wipe(mut t)
        }
        .Sha512 {
            k := Hmac512Key.New(password)
            var t: [Pbkdf2Sha512Len]u8 = [0; Pbkdf2Sha512Len]
            var off := 0
            for b in 1..blocks + 1 {
                Pbkdf2Block512(&k, salt, Trunc[u32](b), iterations, mut t)
                take := if n - off < Pbkdf2Sha512Len { n - off } else { Pbkdf2Sha512Len }
                (mut out[off..off + take]).CopyFrom(t[0..take])
                off += take
            }
            Wipe(mut t)
        }
    }
}
