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

/// Clears the key: tickets can no longer be sealed or opened under it.
/// O(1); allocates nothing.
export TicketKey.Wipe(mut self) {
    crypto.Wipe(mut self.key)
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
// AES-256-GCM sealing of the plaintext with its tag.
SealTicket(k: &TicketKey, nonce: &[12]u8, st: &TicketState, out: mut []u8): int {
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

// OpenTicket is the state a ticket sealed under k holds, none when it was
// not sealed under k (another key, another format, or changed on the way).
OpenTicket(k: &TicketKey, ticket: []u8): ?TicketState {
    if ticket.Len() < 12 + 16 + 1 || ticket.Len() > TicketSealedMax {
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
    var st := TicketState(suite: suite, issued: (i64(hi) << 32) | i64(lo), age_add: age_add, psk: Secret(kind: kind, b: [0; 48]))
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
        age := now - st.issued
        if SuiteHash(st.suite) != kind || age < 0 || age > MaxLifetime * 1000 {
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
    left := MaxLifetime - (time.Wall(io).UnixNanos() / 1_000_000 - issued) / 1000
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
    var msg: [160]u8 = [0; 160]
    var o := Out.New(mut msg)
    nt := NewTicket(lifetime: Trunc[u32](left), age_add: age_add, nonce: &nonce, ticket: ticket[0..n], exts: b"")
    WriteNewTicket(mut o, &nt)
    try w.Send(io, o.b[0..o.at])
}
