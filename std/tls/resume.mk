// Why: a client that reconnects to a server it has spoken to can skip the
// certificate chain and its signatures by resuming the session (RFC 8446
// 2.2), and a server should resume it without storing anything per client.
//
// What: Session (what a client keeps of a ticket) and TicketKey (what a
// server seals its tickets under), the sealed ticket (SealTicket,
// OpenTicket), the pre_shared_key extension on both sides (WritePsk,
// FillBinder, ParsePskOffer, CheckBinder, AcceptPsk, ParsePskSelected), the
// server's NewSessionTicket (SendTicket), and Resumption, what a client's
// handshake hands its connection.
//
// How: RFC 8446 4.2.9, 4.2.11, 4.6.1 and 7.1 with psk_dhe_ke only: every
// resumed handshake still makes a fresh (EC)DHE secret, so forward secrecy
// holds. A ticket is stateless: AES-256-GCM under the server's key, with a
// random 96-bit nonce, over the suite, the issue time, ticket_age_add and
// the resumption PSK. No early data (0-RTT) is offered, sent in a ticket's
// early_data or accepted, so a replayed ClientHello gains its sender
// nothing: without the PSK and the key share it cannot produce the
// client's Finished, and no application data is read before that.

import std.crypto
import std.time

// MaxTicket is the longest ticket a client keeps; a longer one is dropped,
// and the next handshake is a full one.
const MaxTicket: int = 2048

// MaxTicketMsg is the longest NewSessionTicket body a client reads to keep:
// its 13 bytes of fixed fields, a 255-byte nonce, MaxTicket and 1 KiB of
// extensions. A longer one is skipped, as a client that keeps no ticket
// skips every one.
const MaxTicketMsg: int = 3340

// MaxLifetime is the longest a ticket is used, in seconds: 7 days (RFC 8446
// 4.6.1). A server's tickets live this long.
const MaxLifetime: i64 = 604800

// PskDheKe is psk_key_exchange_modes' psk_dhe_ke (RFC 8446 4.2.9), the
// only mode std.tls offers or takes.
const PskDheKe: u8 = 1

// MaxPskTries is how many of a ClientHello's identities a server tries to
// open: a client offers one, and a longer list costs no more than this.
const MaxPskTries: int = 8

// The sealed ticket: its format's version, the additional data it is sealed
// with, and the sizes of its plaintext (version, suite, issue time,
// ticket_age_add, the PSK with its length) and of the ticket (a nonce, the
// sealed plaintext and its tag).
const TicketVersion: u8 = 1
const TicketAad: str = "std.tls ticket 1"
const TicketPlainMax: int = 64
const TicketSealedMax: int = 92

// Format 2 binds the negotiated SNI hostname in the AEAD additional data and
// carries optional mTLS peer authentication metadata in the sealed plaintext.
const TicketVersionV2: u8 = 2
const TicketAadV2Prefix: [17]u8 = [
    b's', b't', b'd', b'.', b't', b'l', b's', b' ',
    b't', b'i', b'c', b'k', b'e', b't', b' ', b'2', 0,
]
const TicketV2PlainMax: int = 592
const TicketV2SealedMax: int = 620

/// A TLS 1.3 session a client can resume (RFC 8446 2.2): a server's ticket,
/// the secret it stands for, and the host it was verified for. Conn.Session
/// returns one; Config.session offers it to a later Client of the same host
/// until the ticket's lifetime ends (7 days at most) or the server's
/// certificate expires, whichever comes first. It holds a secret: Wipe it
/// when it is no longer needed. Plain, Send and Share; about 2.4 KiB.
export struct Session {
    suite: Suite
    psk: [48]u8
    ticket: [MaxTicket]u8
    ticket_len: int
    age_add: u32
    received: i64
    until: i64
    host: [255]u8
    host_len: int
}

/// A session with no ticket, which is never offered: a value to fill, as
/// from Conn.Session. O(1); allocates nothing.
export Session.Empty(): Session {
    return Session(suite: Suite.Aes128Gcm, psk: [0; 48], ticket: [0; MaxTicket], ticket_len: 0, age_add: 0, received: 0, until: 0,
        host: [0; 255], host_len: 0)
}

/// Clears the session's secret and drops its ticket, so it is never
/// offered again. O(1); allocates nothing.
export Session.Wipe(mut self) {
    crypto.Wipe(mut self.psk)
    self.ticket_len = 0
}

// Session.Offerable reports whether a client offers the session for host at
// now (Unix nanoseconds): it holds a ticket, host is the name it was
// verified for, and now is within its life.
Session.Offerable(&self, host: str, now: i64): bool {
    if self.ticket_len == 0 || now < self.received || now >= self.until {
        return false
    }
    b := host.AsBytes()
    if b.Len() != self.host_len {
        return false
    }
    for i in 0..b.Len() {
        if b[i] != self.host[i] {
            return false
        }
    }
    return true
}

// Session.Age is the obfuscated_ticket_age at now (RFC 8446 4.2.11.1): the
// ticket's age in milliseconds plus ticket_age_add, modulo 2^32.
Session.Age(&self, now: i64): u32 {
    ms := (now - self.received) / 1_000_000
    return Trunc[u32](ms) +% self.age_add
}

/// The key a server seals its session tickets with. Give one key to every
/// server that should resume the others' sessions; make a new one to end
/// every session sealed so far, and before about 2^32 tickets (each takes a
/// random 96-bit nonce). It is a secret: Wipe it when done. Plain, Send and
/// Share.
export struct TicketKey {
    key: [32]u8
}

/// A new random ticket key. Errors: Canceled. O(1); allocates nothing.
export TicketKey.New(io: Io): Canceled!TicketKey {
    var k := TicketKey(key: [0; 32])
    try crypto.Random(io, mut k.key)
    return k
}

/// Creates a TicketKey from a caller-supplied 32-byte key (for example a
/// shared cluster key or a rotated key list in Config.ticket_keys). Wipe the
/// caller's copy when no longer needed. O(1); allocates nothing.
export TicketKey.FromBytes(key: [32]u8): TicketKey {
    return TicketKey(key: key)
}

/// Clears the key: tickets can no longer be sealed or opened under it.
/// O(1); allocates nothing.
export TicketKey.Wipe(mut self) {
    crypto.Wipe(mut self.key)
}

// TicketKeyIsZero reports in constant time whether k holds all-zero bytes
// (for example after Wipe), which must never seal or open any ticket.
TicketKeyIsZero(k: &TicketKey): bool {
    var acc: u8 = 0
    for b in k.key {
        acc |= b
    }
    return acc == 0
}

// TicketState is what a ticket seals: the suite of the session, when it was
// issued (Unix milliseconds), its ticket_age_add and its resumption PSK.
struct TicketState {
    suite: Suite
    issued: i64
    age_add: u32
    psk: Secret
}

// SealTicket writes the ticket of st sealed under k with nonce to out (at
// least TicketSealedMax bytes) and returns its length: the nonce, then the
// AES-256-GCM sealing of the plaintext with its tag. Returns 0 if k is wiped.
SealTicket(k: &TicketKey, nonce: &[12]u8, st: &TicketState, out: mut []u8): int {
    if TicketKeyIsZero(k) {
        return 0
    }
    var plain: [TicketPlainMax]u8 = [0; TicketPlainMax]
    var w := Out.New(mut plain)
    w.U8(TicketVersion)
    w.U16(SuiteCode(st.suite))
    w.U32(Trunc[u32](st.issued >> 32))
    w.U32(Trunc[u32](st.issued))
    w.U32(st.age_add)
    w.Vec8(st.psk.Bytes())
    n := w.at
    (mut out[0..12]).CopyFrom(nonce)
    // A 32-byte key, a plaintext of at most 64 bytes and room for it and
    // its tag: neither BadKey nor BadLength.
    var g := crypto.AesGcm.New(&k.key).Must()
    m := g.Seal(nonce, TicketAad.AsBytes(), plain[0..n], mut out[12..12 + n + 16]).Must()
    g.Wipe()
    crypto.Wipe(mut plain)
    return 12 + m
}

// OpenTicket is the state a ticket sealed under k holds, none when k is wiped
// or the ticket was not sealed under k (another key, another format, or
// changed on the way).
OpenTicket(k: &TicketKey, ticket: []u8): ?TicketState {
    if TicketKeyIsZero(k) || ticket.Len() < 12 + 16 + 1 || ticket.Len() > TicketSealedMax {
        return none
    }
    var nonce: [12]u8 = [0; 12]
    (mut nonce[..]).CopyFrom(ticket[0..12])
    var plain: [TicketPlainMax]u8 = [0; TicketPlainMax]
    // A 32-byte key: AesGcm.New cannot fail.
    var g := crypto.AesGcm.New(&k.key).Must()
    n := g.Open(&nonce, TicketAad.AsBytes(), ticket[12..], mut plain) else {
        g.Wipe()
        return none
    }
    g.Wipe()
    st := TicketPlain(plain[0..n])
    crypto.Wipe(mut plain)
    return st
}

// TicketPlain reads a ticket's opened plaintext, none for another format.
TicketPlain(b: []u8): ?TicketState {
    var c := Cursor.New(b)
    v := c.U8() else {
        return none
    }
    code := c.U16() else {
        return none
    }
    hi := c.U32() else {
        return none
    }
    lo := c.U32() else {
        return none
    }
    age_add := c.U32() else {
        return none
    }
    psk := c.Vec8(32, 48) else {
        return none
    }
    if v != TicketVersion || c.Left() != 0 {
        return none
    }
    suite := SuiteOf(code) else {
        return none
    }
    kind := SuiteHash(suite)
    if psk.Len() != HashLen(kind) {
        return none
    }
    issued := (i64(hi) << 32) | i64(lo)
    if issued < 0 {
        return none
    }
    var st := TicketState(suite: suite, issued: issued, age_add: age_add, psk: Secret(kind: kind, b: [0; 48]))
    (mut st.psk.b[0..psk.Len()]).CopyFrom(psk)
    return some(st)
}

// WritePsk writes a ClientHello's pre_shared_key extension (RFC 8446
// 4.2.11), which must be its last: one identity, ticket with the
// obfuscated_ticket_age age, and a binder of hl zero bytes for FillBinder.
WritePsk(w: mut Out, ticket: []u8, age: u32, hl: int) {
    w.U16(ExtPreSharedKey)
    e := w.Open(2)
    ids := w.Open(2)
    w.Vec16(ticket)
    w.U32(age)
    w.Close(ids, 2)
    binders := w.Open(2)
    w.U8(Trunc[u8](hl))
    for _ in 0..hl {
        w.U8(0)
    }
    w.Close(binders, 2)
    w.Close(e, 2)
}

// FillBinder fills the binder that ends msg, a whole ClientHello written
// with WritePsk (RFC 8446 4.2.11.2): over t, the transcript before this
// ClientHello, and msg truncated before its binders list, under the early
// secret of the PSK.
FillBinder(t: &Transcript, early: &Secret, msg: mut []u8) {
    hl := HashLen(early.kind)
    cut := msg.Len() - hl - 3
    var tc := *t
    tc.Add(msg[0..cut])
    var th: [48]u8 = [0; 48]
    tc.Sum(early.kind, mut th)
    var b: [48]u8 = [0; 48]
    BinderValue(early, th[0..hl], mut b)
    (mut msg[msg.Len() - hl..msg.Len()]).CopyFrom(b[0..hl])
}

// PskOffer is a ClientHello's pre_shared_key: the content of its
// identities and binders lists.
struct PskOffer {
    ids: []u8
    binders: []u8
}

// ParsePskOffer reads a ClientHello's pre_shared_key data (RFC 8446
// 4.2.11): identities <7..2^16-1> of PskIdentity (identity <1..2^16-1> and
// obfuscated_ticket_age) and binders <33..2^16-1> of PskBinderEntry
// <32..255>, each list well formed.
ParsePskOffer(data: []u8): Protocol!PskOffer from data {
    var c := Cursor.New(data)
    ids := try c.Vec16(7, 65535)
    binders := try c.Vec16(33, 65535)
    try c.Done()
    var ic := Cursor.New(ids)
    for ic.Left() > 0 {
        _ = try ic.Vec16(1, 65535)
        _ = try ic.U32()
    }
    var bc := Cursor.New(binders)
    for bc.Left() > 0 {
        _ = try bc.Vec8(32, 255)
    }
    return PskOffer(ids: ids, binders: binders)
}

// PskCount is the number of entries in a checked identities (ids) or
// binders list.
PskCount(list: []u8, ids: bool): int {
    var c := Cursor.New(list)
    var n := 0
    for c.Left() > 0 {
        if ids {
            _ = c.Vec16(1, 65535) else {
                return n
            }
            _ = c.U32() else {
                return n
            }
        } else {
            _ = c.Vec8(32, 255) else {
                return n
            }
        }
        n += 1
    }
    return n
}

// CheckBinder checks binder, one of the binders of the ClientHello msg
// (whole, whose binders list content is binders), against the early secret
// of its PSK (RFC 8446 4.2.11.2): over t, the transcript before msg, and
// msg truncated before its binders list. A binder that does not verify is
// decrypt_error; the comparison is constant time.
CheckBinder(alert: mut u8, t: &Transcript, early: &Secret, msg: []u8, binders: []u8, binder: []u8): Protocol!void {
    hl := HashLen(early.kind)
    cut := msg.Len() - 2 - binders.Len()
    var tc := *t
    tc.Add(msg[0..cut])
    var th: [48]u8 = [0; 48]
    tc.Sum(early.kind, mut th)
    var want: [48]u8 = [0; 48]
    BinderValue(early, th[0..hl], mut want)
    ok := binder.Len() == hl && crypto.Equal(binder, want[0..hl])
    crypto.Wipe(mut want)
    if !ok {
        try Bad(alert, AlertDecryptError)
    }
}

// AcceptPsk is the PSK a server resumes with, from the ClientHello msg
// (whole) whose pre_shared_key data is data (RFC 8446 4.2.11): the first
// of its first MaxPskTries identities whose ticket k opens, issued no more
// than MaxLifetime before now (Unix milliseconds) and not after it, of a
// suite with the hash kind; its binder is checked over t, the transcript
// before msg; issued is the ticket's issue time, which a ticket of the
// resumed session keeps. none when no identity qualifies: a full
// handshake. As many binders as identities are required (illegal_parameter
// otherwise), and a binder that does not verify is decrypt_error.
AcceptPsk(alert: mut u8, k: &TicketKey, data: []u8, t: &Transcript, kind: crypto.HashKind, msg: []u8, now: i64): Protocol!?(psk: Secret, index: u16, issued: i64) {
    offer := try ParsePskOffer(data)
    if PskCount(offer.ids, true) != PskCount(offer.binders, false) {
        try Bad(alert, AlertIllegalParameter)
    }
    var ic := Cursor.New(offer.ids)
    var bc := Cursor.New(offer.binders)
    var i := 0
    for ic.Left() > 0 && i < MaxPskTries {
        ticket := try ic.Vec16(1, 65535)
        _ = try ic.U32()
        binder := try bc.Vec8(32, 255)
        i += 1
        var st := OpenTicket(k, ticket) else {
            continue
        }
        if SuiteHash(st.suite) != kind || st.issued < 0 || now < st.issued {
            st.psk.Wipe()
            continue
        }
        age := now - st.issued
        if age > MaxLifetime * 1000 {
            st.psk.Wipe()
            continue
        }
        var sched := Schedule.WithPsk(kind, st.psk.Bytes())
        CheckBinder(alert, t, &sched.early, msg, offer.binders, binder) else e {
            sched.Wipe()
            st.psk.Wipe()
            fail e
        }
        sched.Wipe()
        return some((psk: st.psk, index: Trunc[u16](i - 1), issued: st.issued))
    }
    return none
}

// ParsePskSelected reads a ServerHello's pre_shared_key data (RFC 8446
// 4.2.11): the selected_identity.
ParsePskSelected(data: []u8): Protocol!u16 {
    var c := Cursor.New(data)
    v := try c.U16()
    try c.Done()
    return v
}

// HasSuiteOf reports whether the suite codes suites hold one of std.tls's
// with the hash kind: a PSK of that hash can be taken.
HasSuiteOf(suites: []u16, kind: crypto.HashKind): bool {
    for code in suites {
        if s := SuiteOf(code) {
            if SuiteHash(s) == kind {
                return true
            }
        }
    }
    return false
}

// Resumption is what a client's handshake hands its connection: whether it
// resumed a session; and, when keep is true (the client keeps tickets), the
// resumption master secret, the suite, the host the server was verified
// for, and the end of the session's life (Unix nanoseconds): the leaf
// certificate's notAfter, or the resumed session's own end.
struct Resumption {
    resumed: bool
    keep: bool
    secret: Secret
    suite: Suite
    host: [255]u8
    host_len: int
    until: i64
}

// Resumption.New is a handshake that resumed nothing and keeps nothing.
Resumption.New(): Resumption {
    return Resumption(resumed: false, keep: false, secret: Secret(kind: crypto.HashKind.Sha256, b: [0; 48]), suite: Suite.Aes128Gcm,
        host: [0; 255], host_len: 0, until: 0)
}

// SendTicket sends one NewSessionTicket (RFC 8446 4.6.1) over w for the
// session of suite whose resumption master secret is res, its ticket sealed
// under k: a random ticket_age_add, the nonce 0 (one ticket per
// connection) and no extensions, so no early data. issued (Unix
// milliseconds) is when the session's full handshake authenticated the
// server: the ticket keeps it, so resuming never makes a session outlive
// MaxLifetime from there, and its lifetime is what is left of that, with
// no ticket once none is.
SendTicket[W: Wire](io: Io, w: mut W, k: &TicketKey, suite: Suite, res: &Secret, issued: i64): Error!void {
    if TicketKeyIsZero(k) {
        return
    }
    now_ms := time.Wall(io).UnixNanos() / 1_000_000
    left := TicketLeftSecs(now_ms, issued, MaxLifetime, false, 0)
    if left <= 0 {
        return
    }
    nonce: [1]u8 = [0]
    var add: [4]u8 = [0; 4]
    try crypto.Random(io, mut add)
    var tn: [12]u8 = [0; 12]
    try crypto.Random(io, mut tn)
    age_add := (u32(add[0]) << 24) | (u32(add[1]) << 16) | (u32(add[2]) << 8) | u32(add[3])
    var st := TicketState(suite: suite, issued: issued, age_add: age_add, psk: ResumptionPsk(res, &nonce))
    var ticket: [TicketSealedMax]u8 = [0; TicketSealedMax]
    n := SealTicket(k, &tn, &st, mut ticket)
    st.psk.Wipe()
    if n <= 0 {
        return
    }
    var msg: [160]u8 = [0; 160]
    var o := Out.New(mut msg)
    nt := NewTicket(lifetime: Trunc[u32](left), age_add: age_add, nonce: &nonce, ticket: ticket[0..n], exts: b"")
    WriteNewTicket(mut o, &nt)
    try w.Send(io, o.b[0..o.at])
}

// SealKeyOf returns the first non-zero ticket key configured on c (c.tickets
// first, then c.ticket_keys in order), or none if none is usable.
SealKeyOf(c: &Config): ?&TicketKey from c {
    if k := c.tickets {
        if !TicketKeyIsZero(k) {
            return some(k)
        }
    }
    for i in 0..c.ticket_keys.Len() {
        if !TicketKeyIsZero(&c.ticket_keys[i]) {
            return some(&c.ticket_keys[i])
        }
    }
    return none
}

// HasTicketKeys reports whether c has at least one non-zero server ticket key.
HasTicketKeys(c: &Config): bool {
    return SealKeyOf(c).IsSome()
}

// TicketLifetimeSecs returns c's effective ticket lifetime in seconds, clamped
// to [1, MaxLifetime], with zero or negative meaning MaxLifetime (7 days).
TicketLifetimeSecs(c: &Config): i64 {
    ns := c.ticket_lifetime.Nanos()
    if ns <= 0 {
        return MaxLifetime
    }
    secs := ns / 1_000_000_000
    if secs < 1 {
        return 1
    }
    if secs > MaxLifetime {
        return MaxLifetime
    }
    return secs
}

// TicketLeftSecs computes the remaining RFC 8446 4.6.1 ticket lifetime in
// seconds, clamped to [0, max_life] even under backward wall-clock skew,
// and further capped by an mTLS peer certificate's NotAfter.
TicketLeftSecs(now_ms: i64, issued: i64, max_life: i64, has_peer_cert: bool, peer_until: i64): i64 {
    if issued < 0 || now_ms < 0 || max_life <= 0 {
        return 0
    }
    elapsed_ms := if now_ms > issued { now_ms - issued } else { i64(0) }
    var left := max_life - elapsed_ms / 1000
    if left <= 0 {
        return 0
    }
    if left > max_life {
        left = max_life
    }
    if has_peer_cert {
        if peer_until <= 0 || now_ms >= peer_until {
            return 0
        }
        cert_left := (peer_until - now_ms) / 1000
        if cert_left <= 0 {
            return 0
        }
        if cert_left < left {
            left = cert_left
        }
    }
    return left
}

// TicketStateV2 is the opened state of a format-2 ticket (or upgraded v1 ticket).
struct TicketStateV2 {
    suite: Suite
    issued: i64
    age_add: u32
    psk: Secret
    has_peer_cert: bool
    peer_until: i64
    peer_subject: [MaxSubjectBytes]u8
    peer_subject_len: int
}

// BuildTicketAadV2 writes "std.tls ticket 2\0" || sni into out and returns its length.
BuildTicketAadV2(sni: []u8, out: mut [272]u8): int {
    (mut out[0..17]).CopyFrom(&TicketAadV2Prefix)
    n := if sni.Len() > 255 { 255 } else { sni.Len() }
    if n > 0 {
        (mut out[17..17 + n]).CopyFrom(sni[0..n])
    }
    return 17 + n
}

// SealTicketV2 seals a format-2 ticket with SNI bound in the AEAD additional
// data. Returns 0 if k is wiped.
SealTicketV2(k: &TicketKey, nonce: &[12]u8, st: &TicketStateV2, sni: []u8, out: mut []u8): int {
    if TicketKeyIsZero(k) {
        return 0
    }
    var plain: [TicketV2PlainMax]u8 = [0; TicketV2PlainMax]
    var w := Out.New(mut plain)
    w.U8(TicketVersionV2)
    w.U16(SuiteCode(st.suite))
    w.U32(Trunc[u32](st.issued >> 32))
    w.U32(Trunc[u32](st.issued))
    w.U32(st.age_add)
    w.Vec8(st.psk.Bytes())
    w.U8(if st.has_peer_cert { 1 } else { 0 })
    w.U32(Trunc[u32](st.peer_until >> 32))
    w.U32(Trunc[u32](st.peer_until))
    w.Vec16(st.peer_subject[0..st.peer_subject_len])
    n := w.at
    var aad: [272]u8 = [0; 272]
    aad_len := BuildTicketAadV2(sni, mut aad)
    (mut out[0..12]).CopyFrom(nonce)
    var g := crypto.AesGcm.New(&k.key).Must()
    m := g.Seal(nonce, aad[0..aad_len], plain[0..n], mut out[12..12 + n + 16]).Must()
    g.Wipe()
    crypto.Wipe(mut plain)
    return 12 + m
}

// TicketPlainV2 parses a format-2 ticket plaintext, returning none on malformed data.
TicketPlainV2(b: []u8): ?TicketStateV2 {
    var c := Cursor.New(b)
    v := c.U8() else { return none }
    code := c.U16() else { return none }
    hi := c.U32() else { return none }
    lo := c.U32() else { return none }
    age_add := c.U32() else { return none }
    psk := c.Vec8(32, 48) else { return none }
    peer_flag := c.U8() else { return none }
    pu_hi := c.U32() else { return none }
    pu_lo := c.U32() else { return none }
    subj := c.Vec16(0, MaxSubjectBytes) else { return none }
    if v != TicketVersionV2 || peer_flag > 1 || c.Left() != 0 {
        return none
    }
    suite := SuiteOf(code) else { return none }
    kind := SuiteHash(suite)
    if psk.Len() != HashLen(kind) {
        return none
    }
    issued := (i64(hi) << 32) | i64(lo)
    peer_until := (i64(pu_hi) << 32) | i64(pu_lo)
    if issued < 0 || (peer_flag == 1 && peer_until <= 0) || (peer_flag == 0 && peer_until != 0) {
        return none
    }
    var st := TicketStateV2(suite: suite, issued: issued, age_add: age_add,
        psk: Secret(kind: kind, b: [0; 48]), has_peer_cert: peer_flag == 1, peer_until: peer_until,
        peer_subject: [0; MaxSubjectBytes], peer_subject_len: subj.Len())
    (mut st.psk.b[0..psk.Len()]).CopyFrom(psk)
    if subj.Len() > 0 {
        (mut st.peer_subject[0..subj.Len()]).CopyFrom(subj)
    }
    return some(st)
}

// OpenTicketV2 opens a format-2 ticket bound to sni under k, optionally
// falling back to format-1 when allow_v1 is true. Returns none if k is wiped.
OpenTicketV2(k: &TicketKey, ticket: []u8, sni: []u8, allow_v1: bool): ?TicketStateV2 {
    if TicketKeyIsZero(k) {
        return none
    }
    if ticket.Len() >= 12 + 16 + 1 && ticket.Len() <= TicketV2SealedMax {
        var nonce: [12]u8 = [0; 12]
        (mut nonce[..]).CopyFrom(ticket[0..12])
        var aad: [272]u8 = [0; 272]
        aad_len := BuildTicketAadV2(sni, mut aad)
        var plain: [TicketV2PlainMax]u8 = [0; TicketV2PlainMax]
        var g := crypto.AesGcm.New(&k.key).Must()
        opened := g.Open(&nonce, aad[0..aad_len], ticket[12..], mut plain) else { -1 }
        g.Wipe()
        if opened >= 0 {
            st := TicketPlainV2(plain[0..opened])
            crypto.Wipe(mut plain)
            return st
        }
        crypto.Wipe(mut plain)
    }
    if allow_v1 {
        if v1 := OpenTicket(k, ticket) {
            return some(TicketStateV2(suite: v1.suite, issued: v1.issued, age_add: v1.age_add, psk: v1.psk,
                has_peer_cert: false, peer_until: 0, peer_subject: [0; MaxSubjectBytes], peer_subject_len: 0))
        }
    }
    return none
}

// OpenTicketAny tries c.tickets and every key in c.ticket_keys in order.
OpenTicketAny(c: &Config, ticket: []u8, sni: []u8, allow_v1: bool): ?TicketStateV2 {
    if k := c.tickets {
        if st := OpenTicketV2(k, ticket, sni, allow_v1) {
            return some(st)
        }
    }
    for i in 0..c.ticket_keys.Len() {
        if st := OpenTicketV2(&c.ticket_keys[i], ticket, sni, allow_v1) {
            return some(st)
        }
    }
    return none
}

// AcceptPskConfig validates a ClientHello pre_shared_key extension against all
// configured ticket keys, SNI AAD binding, lifetime, mTLS policy, client
// certificate NotAfter, and binder HMAC.
AcceptPskConfig(alert: mut u8, c: &Config, data: []u8, t: &Transcript, kind: crypto.HashKind, msg: []u8, sni: []u8, now: i64): Protocol!?(psk: Secret, index: u16, issued: i64, has_peer_cert: bool, peer_until: i64, peer_subject: [MaxSubjectBytes]u8, peer_subject_len: int) {
    offer := try ParsePskOffer(data)
    if PskCount(offer.ids, true) != PskCount(offer.binders, false) {
        try Bad(alert, AlertIllegalParameter)
    }
    max_life := TicketLifetimeSecs(c)
    allow_v1 := !c.require_client_cert && c.select_cert.IsNone()
    var ic := Cursor.New(offer.ids)
    var bc := Cursor.New(offer.binders)
    var i := 0
    for ic.Left() > 0 && i < MaxPskTries {
        ticket := try ic.Vec16(1, 65535)
        _ = try ic.U32()
        binder := try bc.Vec8(32, 255)
        i += 1
        var st := OpenTicketAny(c, ticket, sni, allow_v1) else {
            continue
        }
        if SuiteHash(st.suite) != kind || st.issued < 0 || now < st.issued {
            st.psk.Wipe()
            continue
        }
        age := now - st.issued
        if age > max_life * 1000 || (c.require_client_cert && !st.has_peer_cert) || (st.has_peer_cert && (st.peer_until <= 0 || now >= st.peer_until)) {
            st.psk.Wipe()
            continue
        }
        var sched := Schedule.WithPsk(kind, st.psk.Bytes())
        CheckBinder(alert, t, &sched.early, msg, offer.binders, binder) else e {
            sched.Wipe()
            st.psk.Wipe()
            fail e
        }
        sched.Wipe()
        return some((psk: st.psk, index: Trunc[u16](i - 1), issued: st.issued, has_peer_cert: st.has_peer_cert,
            peer_until: st.peer_until, peer_subject: st.peer_subject, peer_subject_len: st.peer_subject_len))
    }
    return none
}

// SendTicketConfig seals and sends a format-2 NewSessionTicket bound to sni
// and peer authentication state using c's primary non-zero ticket key and
// lifetime (clamped against backward clock skew and client cert NotAfter).
SendTicketConfig[W: Wire](io: Io, w: mut W, c: &Config, suite: Suite, res: &Secret, issued: i64, sni: []u8, peer: &PeerInfo): Error!void {
    key := SealKeyOf(c) else {
        return
    }
    max_life := TicketLifetimeSecs(c)
    now_ms := time.Wall(io).UnixNanos() / 1_000_000
    left := TicketLeftSecs(now_ms, issued, max_life, peer.has_peer_cert, peer.peer_until)
    if left <= 0 {
        return
    }
    nonce: [1]u8 = [0]
    var add: [4]u8 = [0; 4]
    try crypto.Random(io, mut add)
    var tn: [12]u8 = [0; 12]
    try crypto.Random(io, mut tn)
    age_add := (u32(add[0]) << 24) | (u32(add[1]) << 16) | (u32(add[2]) << 8) | u32(add[3])
    var st := TicketStateV2(suite: suite, issued: issued, age_add: age_add, psk: ResumptionPsk(res, &nonce),
        has_peer_cert: peer.has_peer_cert, peer_until: peer.peer_until, peer_subject: peer.peer_subject,
        peer_subject_len: peer.peer_subject_len)
    var ticket: [TicketV2SealedMax]u8 = [0; TicketV2SealedMax]
    n := SealTicketV2(key, &tn, &st, sni, mut ticket)
    st.psk.Wipe()
    if n <= 0 {
        return
    }
    var msg: [720]u8 = [0; 720]
    var o := Out.New(mut msg)
    nt := NewTicket(lifetime: Trunc[u32](left), age_add: age_add, nonce: &nonce, ticket: ticket[0..n], exts: b"")
    WriteNewTicket(mut o, &nt)
    try w.Send(io, o.b[0..o.at])
}
