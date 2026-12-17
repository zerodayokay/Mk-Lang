// Why: Ed25519Public.Verify takes another route to the same point as
// Ed25519.Verify (tables made once, scalars split at bit 128), so every
// answer of the two must agree, on good signatures and on every kind of
// bad one, and both must keep RFC 8032's and Go's semantics.
// What: test blocks ("mk test --std std.crypto -run Ed25519Public") over
// Ed25519.Verify, Ed25519Public.New and Ed25519Public.Verify, and the
// tables and multiply behind them (HalfTable, PtTimes2e128,
// PtDoubleMultHalves, BaseNaf128).
// How: RFC 8032 7.1 tests 1 to 3 as std-crypto_ed25519_test.go holds them
// (Go's crypto/ed25519 reproduces them there,
// TestSTDCRYPTO_Ed25519ModelMatchesRFC8032); the S and key edges Verify
// documents; signatures that hold only for the key's own bytes, under keys
// of small and mixed order and a key whose y is not reduced, found by
// trying R = [r]B + [j]T over j (cofactorless verification accepts exactly
// those with [-k]T = [j]T); seeded random keys and messages through Sign;
// and the split multiply against PtDoubleMult and the table against points
// computed here. A key's answers are compared between the two verifiers,
// never only against a stored bit.

import std.encoding

// TxEdVec is one RFC 8032 7.1 test: seed, public key, message and
// signature, in hex.
struct TxEdVec {
    seed: str
    public: str
    msg: str
    sig: str
}

const TxEdRfc: [3]TxEdVec = [
    TxEdVec(seed: "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60",
        public: "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a", msg: "",
        sig: "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b"),
    TxEdVec(seed: "4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb",
        public: "3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c", msg: "72",
        sig: "92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00"),
    TxEdVec(seed: "c5aa8df43f9f837bedb7442f31dcb7b166d38535076f094b85ce3a2e0b4458f7",
        public: "fc51cd8e6218a1a38da47ed00230f0580816ed13ba3303ac5deb911548908025", msg: "af82",
        sig: "6291d657deec24024827e69c3abe01a30ce548a284743a445e3680d7db5ac3ac18ff9b538d16f290ae67f760984dc6594a7c15e9716ed28dc027beceea1ec40a"),
]

// TxEdFill copies the bytes of the hex s into out, which has their count.
TxEdFill(a: &Arena, s: str, out: mut []u8) {
    b := encoding.HexDecode(a, s).Must() // the tests' hex is valid
    out.CopyFrom(b)
}

// TxEdKey32 is the 32 bytes of the hex s.
TxEdKey32(a: &Arena, s: str): [32]u8 {
    var r: [32]u8 = [0; 32]
    TxEdFill(a, s, mut r)
    return r
}

// TxEdAgree reports whether Ed25519.Verify and Ed25519Public.Verify give
// the same answer for (public, msg, sig), New failing exactly when public is
// not a point; the answer is in ok.
TxEdAgree(public: &[32]u8, msg: []u8, sig: &[64]u8, ok: mut bool): bool {
    plain := Ed25519.Verify(public, msg, sig)
    *ok = plain
    key := Ed25519Public.New(public) else e {
        bad := match e {
            BadKey { true }
            _ { false }
        }
        return bad && !plain && PtFromBytes(public).IsNone()
    }
    return PtFromBytes(public).IsSome() && key.Verify(msg, sig) == plain
}

// TxEdSame is TxEdAgree with the answer it expects: the two agree and say
// want.
TxEdSame(public: &[32]u8, msg: []u8, sig: &[64]u8, want: bool): bool {
    var ok := false
    return TxEdAgree(public, msg, sig, mut ok) && ok == want
}

// TxEdFlip is sig with bit i flipped.
TxEdFlip(sig: &[64]u8, i: int): [64]u8 {
    var s := *sig
    s[i / 8] = s[i / 8] ^ Trunc[u8](1 << (i % 8))
    return s
}

// TxEdWithS is sig with S replaced by s.
TxEdWithS(sig: &[64]u8, s: &[32]u8): [64]u8 {
    var out := *sig
    (mut out[32..64]).CopyFrom(s[..])
    return out
}

// TxEdAddL is s + L, 256-bit little-endian (s below 2^255, so no carry
// leaves the top byte).
TxEdAddL(s: &[32]u8): [32]u8 {
    var out: [32]u8 = [0; 32]
    var c: u64 = 0
    for i in 0..32 {
        t := u64(s[i]) + u64(ScL[i]) + c
        out[i] = Trunc[u8](t)
        c = t >> 8
    }
    return out
}

// TxEdAdd is p + q.
TxEdAdd(p: &Pt, q: &Pt): Pt {
    c := CachedOf(q)
    r := P1Add(p, &c)
    return PtFromP1(&r)
}

// TxEdScalar is the scalar of the 32 seeded bytes from n, below 2^255.
TxEdScalar(n: u64): [32]u8 {
    var s: [32]u8 = [0; 32]
    for i in 0..4 {
        PutLe64(mut s, 8 * i, TxCaMix(n +% Cast[u64](i)))
    }
    s[31] = s[31] & 127
    return s
}

// TxEdTorsionSigs tries, for each of n seeded messages, the eight
// signatures R_j || S_j with R_j = [r]B + [j]T and S_j = k_j a + r (k_j the
// challenge of R_j), under public, which must encode [a]B + T for a point T
// of order dividing 8. Exactly those with [-k_j]T = [j]T hold, which the
// verifiers must find for themselves; k_j depends on the key's bytes as
// given. It reports whether the two verifiers agree on every one, and counts
// the good ones in good and the others in bad.
TxEdTorsionSigs(
    public: &[32]u8,
    a: &[32]u8,
    t: &Pt,
    n: int,
    seed: u64,
    good: mut int,
    bad: mut int,
): bool {
    for m in 0..n {
        var msg: [24]u8 = [0; 24]
        PutLe64(mut msg, 0, TxCaMix(seed +% Cast[u64](m)))
        PutLe64(mut msg, 8, Cast[u64](m))
        rw := TxEdWide(seed +% 1000 +% Cast[u64](m))
        r := ScReduce64(&rw)
        var rj := PtBaseMult(&r)
        for _ in 0..8 {
            var sig: [64]u8 = [0; 64]
            re := PtBytes(&rj)
            (mut sig[0..32]).CopyFrom(&re)
            k := EdChallenge(public, msg[..], &sig)
            sv := ScMulAdd(&k, a, &r)
            (mut sig[32..64]).CopyFrom(&sv)
            var ok := false
            if !TxEdAgree(public, msg[..], &sig, mut ok) {
                return false
            }
            if ok {
                *good += 1
            } else {
                *bad += 1
            }
            rj = TxEdAdd(&rj, t)
        }
    }
    return true
}

// TxEdWide is 64 seeded bytes from n.
TxEdWide(n: u64): [64]u8 {
    var h: [64]u8 = [0; 64]
    for i in 0..8 {
        PutLe64(mut h, 8 * i, TxCaMix(n *% 8 +% Cast[u64](i)))
    }
    return h
}

// TxEdHalvesSame reports whether PtDoubleMultHalves over A's tables gives
// PtDoubleMult's [a]A + [b]B (a and b below 2^255, PtDoubleMult's domain).
TxEdHalvesSame(a: &[32]u8, pa: &Pt, b: &[32]u8): bool {
    at := HalfTable(pa)
    p128 := PtTimes2e128(pa)
    at128 := HalfTable(&p128)
    r1 := PtDoubleMultHalves(a, &at, &at128, b)
    r2 := PtDoubleMult(a, pa, b)
    e1 := PtBytes(&r1)
    e2 := PtBytes(&r2)
    return Equal(&e1, &e2)
}

// TxEdAffineIs reports whether q is p's affine cached form.
TxEdAffineIs(q: &Affine, p: &Pt): bool {
    zi := FeInvert(p.z)
    x := FeMul(p.x, zi)
    y := FeMul(p.y, zi)
    m := FeEq(q.ypx, FeAdd(y, x)) & FeEq(q.ymx, FeSub(y, x)) & FeEq(q.t2d, FeMul(FeMul(x, y), D2))
    return m != 0
}

test "Ed25519Public: RFC 8032 7.1 tests 1 to 3 sign and verify, and both verifiers refuse a changed message, R or S" (sys: &System) {
    a := sys.arena
    for v in TxEdRfc {
        seed := TxEdKey32(a, v.seed)
        public := TxEdKey32(a, v.public)
        msg := encoding.HexDecode(a, v.msg).Must() // the tests' hex is valid
        var want: [64]u8 = [0; 64]
        TxEdFill(a, v.sig, mut want)
        sk := Ed25519.FromSeed(&seed)
        Assert(Equal(sk[32..64], &public))
        sig := Ed25519.Sign(&sk, msg)
        Assert(Equal(&sig, &want))
        Assert(TxEdSame(&public, msg, &sig, true))
        for bit in [0, 7, 100, 255, 256, 300, 500, 509] {
            f := TxEdFlip(&sig, bit)
            Assert(TxEdSame(&public, msg, &f, false))
        }
        var longer: [3]u8 = [0; 3]
        (mut longer[0..msg.Len()]).CopyFrom(msg)
        Assert(TxEdSame(&public, longer[0..msg.Len() + 1], &sig, false))
        if msg.Len() > 0 {
            var m2: [2]u8 = [0; 2]
            (mut m2[0..msg.Len()]).CopyFrom(msg)
            m2[0] = m2[0] ^ 1
            Assert(TxEdSame(&public, m2[0..msg.Len()], &sig, false))
        }
    }
}

test "Ed25519Public: S + L, S = L and S's top bits are refused by both; a key that is not a point fails New with BadKey and every Verify" (sys: &System) {
    a := sys.arena
    v := TxEdRfc[1]
    public := TxEdKey32(a, v.public)
    msg := encoding.HexDecode(a, v.msg).Must() // the tests' hex is valid
    var sig: [64]u8 = [0; 64]
    TxEdFill(a, v.sig, mut sig)
    var s: [32]u8 = [0; 32]
    (mut s[..]).CopyFrom(sig[32..64])
    // S + L: the same point equation, refused because S is not canonical.
    sl := TxEdAddL(&s)
    w1 := TxEdWithS(&sig, &sl)
    Assert(TxEdSame(&public, msg, &w1, false))
    w2 := TxEdWithS(&sig, &ScL)
    Assert(TxEdSame(&public, msg, &w2, false))
    for bit in [509, 510, 511] {
        f := TxEdFlip(&sig, bit)
        Assert(TxEdSame(&public, msg, &f, false))
    }
    // y = 2 has no x on the curve, and neither has y = p + 2, the same y
    // not reduced, here with the sign bit set.
    for k in ["0200000000000000000000000000000000000000000000000000000000000000",
        "efffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"] {
        nk := TxEdKey32(a, k)
        Assert(PtFromBytes(&nk).IsNone())
        Assert(TxEdSame(&nk, msg, &sig, false))
    }
}

test "Ed25519Public: signatures that hold only under the key's own bytes, for keys of small and mixed order and with y = p and y = p + 1, agree with Verify" (sys: &System) {
    a := sys.arena
    var zero: [32]u8 = [0; 32]
    // y = p is y = 0 not reduced, a point of order 4 (x = +-sqrt(-1)), with
    // and without the sign bit; y = p + 1 is the identity; then the
    // canonical point of order 4 and one of order 8.
    keys := ["edffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f",
        "edffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff",
        "eeffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f",
        "0000000000000000000000000000000000000000000000000000000000000000",
        "c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac037a"]
    var seed: u64 = 8032
    for ks in keys {
        public := TxEdKey32(a, ks)
        t := PtFromBytes(&public) else {
            Assert(false) // each is a point
            return
        }
        var good := 0
        var bad := 0
        Assert(TxEdTorsionSigs(&public, &zero, &t, 16, seed, mut good, mut bad))
        Assert(good > 0)
        seed = seed +% 100
    }
    // Mixed order: A = [x]B + T8, encoded canonically, so both the prime
    // part and the torsion part of [k]A count.
    t8 := TxEdKey32(a, keys[4])
    t := PtFromBytes(&t8) else {
        Assert(false) // a point of order 8
        return
    }
    for i in 0..3 {
        xw := TxEdWide(77 +% Cast[u64](i))
        x := ScReduce64(&xw)
        xb := PtBaseMult(&x)
        pa := TxEdAdd(&xb, &t)
        public := PtBytes(&pa)
        var good := 0
        var bad := 0
        Assert(TxEdTorsionSigs(&public, &x, &t, 16, 9000 +% Cast[u64](i) *% 100, mut good, mut bad))
        Assert(good > 0 && bad > 0)
    }
}

test "Ed25519Public: agrees with Verify on 2,000 seeded keys and messages signed by Sign, and on each with one bit of the signature or message flipped" (sys: &System) {
    var msg: [97]u8 = [0; 97]
    for n in 0..2000 {
        nn := Cast[u64](n) *% 16
        var seed: [32]u8 = [0; 32]
        for i in 0..4 {
            PutLe64(mut seed, 8 * i, TxCaMix(nn +% Cast[u64](i)))
        }
        len := n % 97
        for i in 0..len {
            msg[i] = Trunc[u8](TxCaMix(nn +% 4 +% Cast[u64](i)))
        }
        sk := Ed25519.FromSeed(&seed)
        sig := Ed25519.Sign(&sk, msg[0..len])
        var public: [32]u8 = [0; 32]
        (mut public[..]).CopyFrom(sk[32..64])
        key := Ed25519Public.New(&public).Must() // a key from FromSeed is a point
        Assert(key.Verify(msg[0..len], &sig))
        Assert(Ed25519.Verify(&public, msg[0..len], &sig))
        f := TxEdFlip(&sig, Trunc[int](TxCaMix(nn +% 13) % 512))
        Assert(key.Verify(msg[0..len], &f) == Ed25519.Verify(&public, msg[0..len], &f))
        Assert(!key.Verify(msg[0..len], &f))
        if len > 0 {
            j := Trunc[int](TxCaMix(nn +% 14) % Cast[u64](len))
            msg[j] = msg[j] ^ 4
            Assert(!key.Verify(msg[0..len], &sig))
            Assert(!Ed25519.Verify(&public, msg[0..len], &sig))
        }
    }
}

test "Ed25519Public: PtDoubleMultHalves gives PtDoubleMult's point at the halves' edges and on seeded scalars, for keys of every order" (sys: &System) {
    a := sys.arena
    var edges: [8][32]u8 = [[0; 32]; 8]
    edges[1][0] = 1
    for i in 0..16 {
        edges[2][i] = 0xFF // 2^128 - 1: the low half's largest
    }
    edges[3][16] = 1 // 2^128: the high half's smallest
    edges[4] = ScL
    edges[4][0] = edges[4][0] - 1 // L - 1
    edges[5] = [0xFF; 32]
    edges[5][31] = 0x7F // 2^255 - 1, PtDoubleMult's largest
    edges[6] = TxEdScalar(5)
    edges[7] = TxEdScalar(6)
    var pts: [6]Pt = [PtIdentity; 6]
    var seed: [32]u8 = [3; 32]
    sk := Ed25519.FromSeed(&seed)
    var pk: [32]u8 = [0; 32]
    (mut pk[..]).CopyFrom(sk[32..64])
    pts[0] = PtFromBytes(&pk).Must() // a key from FromSeed is a point
    small := ["edffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f",
        "c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac037a",
        "ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f"]
    for i in 0..3 {
        b := TxEdKey32(a, small[i])
        pts[1 + i] = PtFromBytes(&b).Must() // small-order points
    }
    pts[4] = TxEdAdd(&pts[0], &pts[2])
    pts[5] = PtNeg(&pts[4])
    for p in pts {
        for i in 0..8 {
            for j in 0..8 {
                Assert(TxEdHalvesSame(&edges[i], &p, &edges[(j + 3 * i) % 8]))
            }
        }
    }
    // 2^256 - 1 in both halves: beyond PtDoubleMult's domain, so against
    // its value mod L, the same point for a key of prime order.
    full: [32]u8 = [0xFF; 32]
    var wide: [64]u8 = [0; 64]
    (mut wide[0..32]).CopyFrom(&full)
    red := ScReduce64(&wide)
    at := HalfTable(&pts[0])
    p128 := PtTimes2e128(&pts[0])
    at128 := HalfTable(&p128)
    r1 := PtDoubleMultHalves(&full, &at, &at128, &full)
    r2 := PtDoubleMult(&red, &pts[0], &red)
    e1 := PtBytes(&r1)
    e2 := PtBytes(&r2)
    Assert(Equal(&e1, &e2))
}

test "Ed25519Public: BaseNaf and BaseNaf128 hold the odd multiples of B and of [2^128]B, and HalfTable the odd multiples of its point" (sys: &System) {
    var one: [32]u8 = [0; 32]
    one[0] = 1
    var two128: [32]u8 = [0; 32]
    two128[16] = 1
    b := PtBaseMult(&one)
    b128 := PtBaseMult(&two128)
    d128 := PtTimes2e128(&b)
    e1 := PtBytes(&d128)
    e2 := PtBytes(&b128)
    Assert(Equal(&e1, &e2))
    b2 := TxEdAdd(&b, &b)
    b1282 := TxEdAdd(&b128, &b128)
    var p := b
    var q := b128
    for i in 0..64 {
        ne := NafEntry(i)
        n128 := Naf128Entry(i)
        Assert(TxEdAffineIs(&ne, &p))
        Assert(TxEdAffineIs(&n128, &q))
        p = TxEdAdd(&p, &b2)
        q = TxEdAdd(&q, &b1282)
    }
    var seed: [32]u8 = [9; 32]
    sk := Ed25519.FromSeed(&seed)
    var pk: [32]u8 = [0; 32]
    (mut pk[..]).CopyFrom(sk[32..64])
    pa := PtFromBytes(&pk).Must() // a key from FromSeed is a point
    at := HalfTable(&pa)
    pa2 := TxEdAdd(&pa, &pa)
    var m := pa
    for i in 0..HalfN {
        Assert(TxEdAffineIs(&at[i], &m))
        m = TxEdAdd(&m, &pa2)
    }
}
