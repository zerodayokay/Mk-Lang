// Why: PostgreSQL 10+ defaults to SCRAM-SHA-256 (RFC 5802 / RFC 7677) for
// password authentication, requiring SASLprep normalization, cryptographic
// nonces, bounded PBKDF2-HMAC-SHA256, and constant-time server verification.
//
// What: SaslPrep, ScramEscapeUser, ScramClient (Begin, BeginWithNonce,
// ProcessServerFirst, VerifyServerFinal), and key-wiping helpers.
//
// How: uses std.text.Normalize(Nfkc), std.crypto.{Random, Pbkdf2, Hmac256,
// Equal, Wipe}, std.hash.Sha256, and std.encoding.{Base64Encode, Base64Decode};
// wipes intermediate keys and derived proofs on every exit path.

import std.crypto
import std.encoding
import std.hash
import std.text

// IsSaslMapToNothing reports RFC 3454 Table B.1 characters mapped to nothing.
IsSaslMapToNothing(cp: u32): bool {
    return cp == 0x00AD || cp == 0x034F || cp == 0x1806 || (cp >= 0x180B && cp <= 0x180D) || (cp >= 0x200B && cp <= 0x200D) || cp == 0x2060 || (cp >= 0xFE00 && cp <= 0xFE0F) || cp == 0xFEFF
}

// IsSaslNonAsciiSpace reports RFC 3454 Table C.1.2 non-ASCII space characters.
IsSaslNonAsciiSpace(cp: u32): bool {
    return cp == 0x00A0 || cp == 0x1680 || (cp >= 0x2000 && cp <= 0x200B) || cp == 0x202F || cp == 0x205F || cp == 0x3000
}

// IsSaslProhibited reports RFC 4013 section 2.3 prohibited output code points.
IsSaslProhibited(cp: u32): bool {
    // C.1.2 remaining non-ASCII spaces (already mapped, reject if NFKC produced one)
    if IsSaslNonAsciiSpace(cp) {
        return true
    }
    // C.2.1 ASCII control characters
    if cp <= 0x001F || cp == 0x007F {
        return true
    }
    // C.2.2 Non-ASCII control characters
    if (cp >= 0x0080 && cp <= 0x009F) || cp == 0x06DD || cp == 0x070F || cp == 0x180E || cp == 0x200C || cp == 0x200D || cp == 0x2028 || cp == 0x2029 || (cp >= 0x2060 && cp <= 0x2063) || (cp >= 0x206A && cp <= 0x206F) || cp == 0xFEFF || (cp >= 0xFFF9 && cp <= 0xFFFC) || (cp >= 0x1D173 && cp <= 0x1D17A) {
        return true
    }
    // C.3 Private use
    if (cp >= 0xE000 && cp <= 0xF8FF) || (cp >= 0xF0000 && cp <= 0xFFFFD) || (cp >= 0x100000 && cp <= 0x10FFFD) {
        return true
    }
    // C.4 Non-character code points
    if (cp >= 0xFDD0 && cp <= 0xFDEF) || (cp & 0xFFFF) >= 0xFFFE {
        return true
    }
    // C.6 Inappropriate for plain text / replacement
    if cp == 0xFFFD {
        return true
    }
    // C.7 Inappropriate for canonical representation
    if cp >= 0x2FF0 && cp <= 0x2FFB {
        return true
    }
    // C.8 Change display properties or are deprecated
    if cp == 0x0340 || cp == 0x0341 || cp == 0x200E || cp == 0x200F || (cp >= 0x202A && cp <= 0x202E) {
        return true
    }
    // C.9 Tagging characters
    if cp == 0xE0001 || (cp >= 0xE0020 && cp <= 0xE007F) {
        return true
    }
    return false
}

// SaslPrepBytes normalizes a SCRAM password per RFC 4013 (SASLprep) into a
// mutable byte slice in a so the caller can wipe it via crypto.Wipe.
SaslPrepBytes(a: &Arena, input: str): Error!mut []u8 from a {
    // Fast path for printable ASCII (0x20..=0x7E).
    var ascii_ok := true
    for b in input.AsBytes() {
        if b < 0x20 || b >= 0x7F {
            ascii_ok = false
            break
        }
    }
    if ascii_ok {
        out := try a.BytesUninit(input.Len())
        out.CopyFrom(input.AsBytes())
        return out
    }

    var scratch := try a.Sub()
    defer scratch.Free()
    var mapped := Text.New(&scratch)
    for ch in input.Scalars() {
        cp := u32(ch)
        if IsSaslMapToNothing(cp) {
            continue
        }
        if IsSaslNonAsciiSpace(cp) {
            try mapped.PushChar(' ')
            continue
        }
        try mapped.PushChar(ch)
    }
    norm := try text.Normalize(&scratch, mapped.Str(), text.Form.Nfkc)
    for ch in norm.Scalars() {
        if IsSaslProhibited(u32(ch)) {
            fail ScramFailed
        }
    }
    out := try a.BytesUninit(norm.Len())
    out.CopyFrom(norm.AsBytes())
    return out
}

// SaslPrep normalizes a SCRAM password per RFC 4013 (SASLprep):
// maps non-ASCII spaces to ' ', strips B.1 code points, applies NFKC,
// and rejects prohibited control/private/non-character code points.
SaslPrep(a: &Arena, input: str): Error!str from a {
    raw := try SaslPrepBytes(a, input)
    return str.From(raw[..]).Must()
}

// ScramEscapeUser escapes '=' as "=3D" and ',' as "=2C" per RFC 5802 section 5.1.
ScramEscapeUser(a: &Arena, user: str): OutOfMemory!str from a {
    var t := Text.New(a)
    for ch in user.Scalars() {
        if ch == '=' {
            try t.Push("=3D")
        } else if ch == ',' {
            try t.Push("=2C")
        } else {
            try t.PushChar(ch)
        }
    }
    return t.Done()
}

// ScramState holds the in-flight SCRAM-SHA-256 handshake state in an arena.
view struct ScramState {
    client_nonce: str
    client_first_bare: str
    expected_server_sig: [32]u8
    has_expected_sig: bool
}

// Wipe clears the stored expected server signature so interrupted handshakes
// do not leave authentication material in memory.
ScramState.Wipe(mut self) {
    crypto.Wipe(mut self.expected_server_sig[..])
    self.has_expected_sig = false
}

// ScramBegin starts a SCRAM-SHA-256 handshake with an 18-byte random client nonce.
ScramBegin(a: &Arena, io: Io, user: str): Error!(state: ScramState, client_first: str) from a {
    var raw: [18]u8 = [0; 18]
    try crypto.Random(io, mut raw[..])
    nonce := try encoding.Base64Encode(a, &raw, encoding.Base64Raw)
    crypto.Wipe(mut raw[..])
    return try ScramBeginWithNonce(a, user, nonce)
}

// ScramBeginWithNonce starts a SCRAM-SHA-256 handshake using a caller-supplied nonce
// (used directly by RFC 7677 deterministic vector tests).
ScramBeginWithNonce(
    a: &Arena,
    user: str,
    client_nonce: str,
): Error!(state: ScramState, client_first: str) from a {
    if client_nonce.Len() == 0 || HasNulByte(user) {
        fail ScramFailed
    }
    // Nonce must contain only printable ASCII excluding ','.
    for b in client_nonce.AsBytes() {
        if b < 0x21 || b > 0x7E || b == b',' {
            fail ScramFailed
        }
    }
    esc_user := try ScramEscapeUser(a, user)
    var bare := Text.New(a)
    try bare.Push("n=")
    try bare.Push(esc_user)
    try bare.Push(",r=")
    try bare.Push(client_nonce)
    bare_str := bare.Done()

    var full := Text.New(a)
    try full.Push("n,,")
    try full.Push(bare_str)
    st := ScramState(
        client_nonce: try a.Dup(client_nonce),
        client_first_bare: bare_str,
        expected_server_sig: [0; 32],
        has_expected_sig: false,
    )
    return (state: st, client_first: full.Done())
}

// ParseServerFirst extracts r=, s=, i= from a server-first-message strictly per RFC 5802.
ParseServerFirst(
    msg: str,
    client_nonce: str,
    min_iters: int,
    max_iters: int,
): Error!(server_nonce: str, salt_b64: str, iters: int) from msg {
    var idx := 0
    var server_nonce: str = ""
    var salt_b64: str = ""
    var iter_str: str = ""
    for part in msg.Split(",") {
        if part.Len() < 2 || part.Byte(1) != b'=' {
            fail ScramFailed
        }
        key := part.Byte(0)
        val := part[2..]
        if key == b'm' {
            // Mandatory unsupported extension per RFC 5802 section 5.1.
            fail ScramFailed
        }
        if idx == 0 {
            if key != b'r' {
                fail ScramFailed
            }
            server_nonce = val
        } else if idx == 1 {
            if key != b's' {
                fail ScramFailed
            }
            salt_b64 = val
        } else if idx == 2 {
            if key != b'i' {
                fail ScramFailed
            }
            iter_str = val
        } else {
            // RFC 5802 optional extensions must use single ASCII alpha keys and not duplicate r/s/i.
            if key == b'r' || key == b's' || key == b'i' {
                fail ScramFailed
            }
            if !((key >= b'a' && key <= b'z') || (key >= b'A' && key <= b'Z')) {
                fail ScramFailed
            }
        }
        idx += 1
    }
    if idx < 3 {
        fail ScramFailed
    }

    // Server nonce must start with client_nonce, include non-empty server entropy,
    // and contain only RFC 5802 printable ASCII excluding ','.
    if !server_nonce.StartsWith(client_nonce) || server_nonce.Len() <= client_nonce.Len() {
        fail ScramFailed
    }
    for b in server_nonce.AsBytes() {
        if b < 0x21 || b > 0x7E {
            fail ScramFailed
        }
    }
    if salt_b64.Len() == 0 {
        fail ScramFailed
    }
    // Reject non-digit or leading-zero/signed iteration counts.
    if iter_str.Len() == 0 || iter_str.Byte(0) < b'1' || iter_str.Byte(0) > b'9' {
        fail ScramFailed
    }
    for b in iter_str.AsBytes() {
        if b < b'0' || b > b'9' {
            fail ScramFailed
        }
    }
    iters64 := iter_str.ParseInt() else fail ScramFailed
    min_lim := if min_iters > 0 { min_iters } else { 4096 }
    max_lim := if max_iters > 0 { max_iters } else { 1_000_000 }
    if iters64 < i64(min_lim) || iters64 > i64(max_lim) {
        fail ScramFailed
    }
    return (server_nonce, salt_b64, iters: int(iters64))
}

// ScramProcessServerFirst parses server-first-message, computes client-final-message
// with PBKDF2-HMAC-SHA256, records the expected server signature, and wipes secrets.
ScramProcessServerFirst(
    a: &Arena,
    st: mut ScramState,
    password: str,
    server_first: str,
    min_iters: int,
    max_iters: int,
): Error!str from a {
    parsed := try ParseServerFirst(server_first, st.client_nonce, min_iters, max_iters)
    var scratch := try a.Sub()
    defer scratch.Free()
    salt := encoding.Base64Decode(&scratch, parsed.salt_b64, encoding.Base64) else e {
        match e {
            OutOfMemory { fail OutOfMemory }
            _ { fail ScramFailed }
        }
    }
    norm_pwd := try SaslPrepBytes(&scratch, password)
    defer crypto.Wipe(norm_pwd)

    var salted_pwd: [32]u8 = [0; 32]
    defer crypto.Wipe(mut salted_pwd[..])
    crypto.Pbkdf2(
        crypto.HashKind.Sha256,
        norm_pwd[..],
        salt,
        parsed.iters,
        mut salted_pwd[..],
    ) else fail ScramFailed

    var client_key := crypto.Hmac256(&salted_pwd, b"Client Key")
    defer crypto.Wipe(mut client_key[..])
    var stored_key := hash.Sha256(&client_key)
    defer crypto.Wipe(mut stored_key[..])
    var server_key := crypto.Hmac256(&salted_pwd, b"Server Key")
    defer crypto.Wipe(mut server_key[..])

    // "biws" is Base64("n,,").
    var without_proof := Text.New(&scratch)
    try without_proof.Push("c=biws,r=")
    try without_proof.Push(parsed.server_nonce)
    without_proof_str := without_proof.Str()

    var auth_msg := Text.New(&scratch)
    try auth_msg.Push(st.client_first_bare)
    try auth_msg.Push(",")
    try auth_msg.Push(server_first)
    try auth_msg.Push(",")
    try auth_msg.Push(without_proof_str)
    auth_bytes := auth_msg.Str().AsBytes()

    var client_sig := crypto.Hmac256(&stored_key, auth_bytes)
    defer crypto.Wipe(mut client_sig[..])
    var client_proof: [32]u8 = [0; 32]
    defer crypto.Wipe(mut client_proof[..])
    for i in 0..32 {
        client_proof[i] = client_key[i] ^ client_sig[i]
    }
    proof_b64 := try encoding.Base64Encode(&scratch, &client_proof, encoding.Base64)

    st.expected_server_sig = crypto.Hmac256(&server_key, auth_bytes)
    st.has_expected_sig = true

    var client_final := Text.New(a)
    try client_final.Push(without_proof_str)
    try client_final.Push(",p=")
    try client_final.Push(proof_b64)
    return client_final.Done()
}

// ScramVerifyServerFinal verifies the server's 'v=' signature in constant time
// via crypto.Equal and wipes the stored expected signature.
ScramVerifyServerFinal(a: &Arena, st: mut ScramState, server_final: str): Error!void {
    defer st.Wipe()
    if !st.has_expected_sig {
        fail ScramFailed
    }
    var v_val: ?str = none
    for part in server_final.Split(",") {
        if part.Len() < 2 || part.Byte(1) != b'=' {
            fail ScramFailed
        }
        key := part.Byte(0)
        val := part[2..]
        if key == b'v' {
            if v_val.IsSome() {
                fail ScramFailed
            }
            v_val = some(val)
        } else if key == b'e' {
            fail ScramFailed
        }
    }
    sig_b64 := v_val else fail ScramFailed
    var scratch := try a.Sub()
    defer scratch.Free()
    got_sig := encoding.Base64Decode(&scratch, sig_b64, encoding.Base64) else e {
        match e {
            OutOfMemory { fail OutOfMemory }
            _ { fail ScramFailed }
        }
    }
    if got_sig.Len() != 32 || !crypto.Equal(got_sig, &st.expected_server_sig) {
        fail ScramFailed
    }
}
