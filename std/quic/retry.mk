// Why: QUIC servers protect against handshake flooding by issuing encrypted,
// address-bound, time-limited Retry tokens when half-open connections exceed
// retry_above, and validate Retry integrity tags without storing per-Retry
// state. A token must open one connection only (RFC 9000 8.1.4), so the key
// also remembers the tokens it has redeemed, in bounded memory.
//
// What: RetryTokenKey (New, Wipe, Redeem), RetryTokenResult, MakeRetryToken,
// VerifyRetryToken, and WriteRetryPacket.
//
// How: RFC 9000 sections 8.1 and 17.2.5, RFC 9001 5.8. Retry tokens carry a
// 1-byte Retry marker (0x52) followed by a 12-byte random nonce and AES-128-GCM
// ciphertext binding client IP, port, issue timestamp (10 s lifetime), and
// original DCID. No token is made when the nonce cannot be drawn. Redeem
// records each accepted token's nonce in a fixed table of RetryRedeemCap
// entries, at least the handshakes the default Config keeps in flight; when
// it is full the entry issued first leaves (an expired one, if any is) and
// the issue time at or below which every token is refused rises to it, so a
// token that left the table still cannot be redeemed again. A token that was
// never redeemed is refused only once more than RetryRedeemCap others issued
// no earlier than it have been redeemed.

import std.crypto
import std.net

// Unencrypted prefix byte distinguishing Retry-issued tokens from unknown tokens
// (RFC 9000 8.1.1).
const RetryTokenMarker: u8 = 0x52

// Retry token lifetime: 10 seconds (Section 3.7.2).
const RetryTokenMaxAgeNs: i64 = 10_000_000_000

// Maximum encoded Retry token length: 1 + 12 + 28 + 20 + 16 = 77 bytes.
const MaxRetryTokenLen: int = 77

// Outcome of validating a token carried in a client Initial packet.
enum RetryTokenResult {
    Valid(odcid: Cid)
    InvalidRetry
    NotRetry
}

// Number of redeemed Retry tokens a RetryTokenKey remembers: no fewer than
// the handshakes DefaultConfig keeps in flight (half_open), so redemptions
// during one client's round trip do not crowd out its token.
const RetryRedeemCap: int = 1024

// A redeemed Retry token: its nonce and the time it was issued.
struct RetrySeen {
    nonce: [12]u8
    issued_ns: i64
}

// Per-endpoint key for sealing and verifying Retry tokens (RFC 9000 8.1.4),
// with the tokens Redeem has accepted. Tokens issued at or before floor_ns
// (when has_floor) are refused by Redeem.
struct RetryTokenKey {
    gcm: crypto.AesGcm
    seen: [RetryRedeemCap]RetrySeen
    seen_n: int
    floor_ns: i64
    has_floor: bool
}

// Creates a RetryTokenKey from 16 random bytes, remembering no token. O(1).
RetryTokenKey.New(io: Io): Canceled!RetryTokenKey {
    var k: [16]u8 = [0; 16]
    try crypto.Random(io, mut k)
    gcm := crypto.AesGcm.New(&k).Must()
    crypto.Wipe(mut k)
    empty := RetrySeen(nonce: [0; 12], issued_ns: 0)
    return RetryTokenKey(gcm: gcm, seen: [empty; RetryRedeemCap], seen_n: 0, floor_ns: 0, has_floor: false)
}

// Wipes the underlying AES-GCM key schedule. O(1).
RetryTokenKey.Wipe(mut self) {
    self.gcm.Wipe()
}

// Seals a Retry token binding client addr, odcid, and now_ns into out[0..],
// returning bytes written, or 0 if out is too short or the nonce cannot be
// drawn from io (an undrawn nonce may repeat, and AES-GCM must never seal
// twice under one). O(odcid.n).
MakeRetryToken(io: Io, key: &RetryTokenKey, client: &net.Addr, odcid: &Cid, now_ns: i64, out: mut []u8): int {
    plain_len := 1 + 16 + 2 + 1 + 8 + 1 + odcid.n
    total := 1 + 12 + plain_len + 16
    if out.Len() < total || odcid.n < 0 || odcid.n > MaxCidLen {
        return 0
    }
    var nonce: [12]u8 = [0; 12]
    crypto.Random(io, mut nonce) else {
        return 0
    }
    var plain: [49]u8 = [0; 49]
    plain[0] = RetryTokenMarker
    (mut plain[1..17]).CopyFrom(&client.ip)
    PutBe16(mut plain, 17, client.port)
    plain[19] = if client.v6 { 1 } else { 0 }
    PutBe32(mut plain, 20, Trunc[u32](Trunc[u64](now_ns) >> 32))
    PutBe32(mut plain, 24, Trunc[u32](Trunc[u64](now_ns)))
    plain[28] = Trunc[u8](odcid.n)
    (mut plain[29..29 + odcid.n]).CopyFrom(odcid.b[0..odcid.n])

    out[0] = RetryTokenMarker
    (mut out[1..13]).CopyFrom(&nonce)
    aad: [1]u8 = [RetryTokenMarker]
    _ = key.gcm.Seal(&nonce, &aad, plain[0..plain_len], mut out[13..total]).Must()
    crypto.Wipe(mut plain)
    return total
}

// Validates token against client address, key, and max_age_ns at now_ns,
// without recording it: a token stays valid until it expires. O(token.Len()).
VerifyRetryToken(key: &RetryTokenKey, token: []u8, client: &net.Addr, now_ns: i64, max_age_ns: i64): RetryTokenResult {
    return OpenRetryToken(key, token, client, now_ns, max_age_ns).res
}

// Validates token as VerifyRetryToken does and, when it is valid, records it so
// it is never valid again: a token already redeemed, or issued at or before the
// table's floor, is InvalidRetry. A token that is not valid is not recorded, so
// a presentation from another address cannot spend it. A valid token that was
// never redeemed is refused only after more than RetryRedeemCap tokens issued
// no earlier than it were redeemed: a full table loses its earliest-issued
// entry and refuses everything issued up to it. O(token.Len() +
// RetryRedeemCap); it allocates nothing.
RetryTokenKey.Redeem(mut self, token: []u8, client: &net.Addr, now_ns: i64, max_age_ns: i64): RetryTokenResult {
    opened := OpenRetryToken(&*self, token, client, now_ns, max_age_ns)
    match opened.res {
        .Valid {}
        _ { return opened.res }
    }
    issued_ns := opened.issued_ns
    if self.has_floor && issued_ns <= self.floor_ns {
        return RetryTokenResult.InvalidRetry
    }
    for i in 0..self.seen_n {
        if RetryNonceEqual(&self.seen[i].nonce, token[1..13]) {
            return RetryTokenResult.InvalidRetry
        }
    }
    var entry := RetrySeen(nonce: [0; 12], issued_ns: issued_ns)
    (mut entry.nonce[..]).CopyFrom(token[1..13])
    if self.seen_n < RetryRedeemCap {
        self.seen[self.seen_n] = entry
        self.seen_n += 1
        return opened.res
    }
    // Full: the token issued first leaves, and the floor rises to its issue
    // time so neither it nor anything issued before it is redeemed again.
    var oldest := 0
    for i in 1..RetryRedeemCap {
        if self.seen[i].issued_ns < self.seen[oldest].issued_ns {
            oldest = i
        }
    }
    if issued_ns <= self.seen[oldest].issued_ns {
        self.RaiseFloor(issued_ns)
    } else {
        self.RaiseFloor(self.seen[oldest].issued_ns)
        self.seen[oldest] = entry
    }
    return opened.res
}

// Raises the issue time at or below which Redeem refuses every token. O(1).
RetryTokenKey.RaiseFloor(mut self, ns: i64) {
    if !self.has_floor || ns > self.floor_ns {
        self.floor_ns = ns
        self.has_floor = true
    }
}

// Reports whether the remembered nonce a equals the 12 bytes of b. O(1).
RetryNonceEqual(a: &[12]u8, b: []u8): bool {
    for i in 0..12 {
        if a[i] != b[i] {
            return false
        }
    }
    return true
}

// Opens and checks token, returning its result and, when valid, its issue
// time. O(token.Len()).
OpenRetryToken(key: &RetryTokenKey, token: []u8, client: &net.Addr, now_ns: i64, max_age_ns: i64): (res: RetryTokenResult, issued_ns: i64) {
    if token.Len() == 0 {
        return (res: RetryTokenResult.NotRetry, issued_ns: 0)
    }
    if token[0] != RetryTokenMarker {
        return (res: RetryTokenResult.NotRetry, issued_ns: 0)
    }
    // Minimum valid length: 1 marker + 12 nonce + 29 min plain + 16 tag = 58.
    if token.Len() < 58 || token.Len() > MaxRetryTokenLen {
        return (res: RetryTokenResult.InvalidRetry, issued_ns: 0)
    }
    var nonce: [12]u8 = [0; 12]
    (mut nonce[..]).CopyFrom(token[1..13])
    aad: [1]u8 = [RetryTokenMarker]
    var plain: [49]u8 = [0; 49]
    plen := key.gcm.Open(&nonce, &aad, token[13..], mut plain) else {
        crypto.Wipe(mut plain)
        return (res: RetryTokenResult.InvalidRetry, issued_ns: 0)
    }
    if plen < 29 || plain[0] != RetryTokenMarker {
        crypto.Wipe(mut plain)
        return (res: RetryTokenResult.InvalidRetry, issued_ns: 0)
    }
    for i in 0..16 {
        if plain[1 + i] != client.ip[i] {
            crypto.Wipe(mut plain)
            return (res: RetryTokenResult.InvalidRetry, issued_ns: 0)
        }
    }
    port := ReadBe16(&plain, 17)
    v6 := plain[19] != 0
    if port != client.port || v6 != client.v6 {
        crypto.Wipe(mut plain)
        return (res: RetryTokenResult.InvalidRetry, issued_ns: 0)
    }
    hi := Trunc[u64](ReadBe32(&plain, 20))
    lo := Trunc[u64](ReadBe32(&plain, 24))
    issued_ns := Trunc[i64]((hi << 32) | lo)
    age := now_ns - issued_ns
    if age < 0 || age > max_age_ns {
        crypto.Wipe(mut plain)
        return (res: RetryTokenResult.InvalidRetry, issued_ns: 0)
    }
    odcid_len := int(plain[28])
    if odcid_len > MaxCidLen || 29 + odcid_len != plen {
        crypto.Wipe(mut plain)
        return (res: RetryTokenResult.InvalidRetry, issued_ns: 0)
    }
    odcid := CidFromSlice(plain[29..29 + odcid_len])
    crypto.Wipe(mut plain)
    return (res: RetryTokenResult.Valid(odcid: odcid), issued_ns: issued_ns)
}

// Writes a Retry packet with its 16-byte Retry Integrity Tag into out[0..]
// (RFC 9000 17.2.5, RFC 9001 5.8). Returns bytes written, or 0 if invalid.
WriteRetryPacket(out: mut []u8, dcid: &Cid, scid: &Cid, token: []u8, odcid: &Cid): int {
    if dcid.n > MaxCidLen || scid.n > MaxCidLen || token.Len() == 0 {
        return 0
    }
    body_len := 7 + dcid.n + scid.n + token.Len()
    total := body_len + 16
    if out.Len() < total {
        return 0
    }
    out[0] = 0xc0 | (PktRetry << 4)
    PutBe32(out, 1, Version1)
    out[5] = Trunc[u8](dcid.n)
    (mut out[6..6 + dcid.n]).CopyFrom(dcid.b[0..dcid.n])
    var pos := 6 + dcid.n
    out[pos] = Trunc[u8](scid.n)
    pos += 1
    (mut out[pos..pos + scid.n]).CopyFrom(scid.b[0..scid.n])
    pos += scid.n
    (mut out[pos..pos + token.Len()]).CopyFrom(token)
    pos += token.Len()
    tag := RetryTag(odcid, out[0..pos])
    (mut out[pos..pos + 16]).CopyFrom(&tag)
    return total
}
