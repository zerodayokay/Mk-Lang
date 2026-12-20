// Why: deterministic offline std.sim tests need a reusable in-process mock
// PostgreSQL v3.0 server that supports valid auth modes, hostile auth/framing
// downgrade attacks, multi-shape prepared statements, COPY, LISTEN/NOTIFY, and
// out-of-band CancelRequest without duplicating test harness code.
//
// What: MockConfig, MockCounters, MockHandleScram, MockHandleClient,
// MockServerLoop, and WaitReady helpers shared by tests_sim_pg.mk.
//
// How: runs as a task on std.sim.Sim's simulated loopback network, implementing
// real RFC 7677 SCRAM-SHA-256 (4096 iterations) and per-statement metadata.

import std.atomic
import std.crypto
import std.encoding
import std.hash
import std.net
import std.time

// MockConfig parameterizes the simulated PostgreSQL server.
struct MockConfig {
    // 0 = Trust, 3 = Cleartext, 5 = MD5, 10 = SCRAM-SHA-256, 11 = SCRAM tampered sig,
    // 12 = SCRAM premature AuthOk (skip 11+12), 13 = SCRAM premature AuthOk (skip 12),
    // 14 = premature 'Z' without AuthOk, 15 = SCRAM->MD5 downgrade,
    // 16 = SCRAM->Cleartext downgrade, 17 = SCRAM premature 'Z' mid-exchange.
    auth_mode: int
    password: str
    max_accepts: int
    notify_on_listen: bool
    parse_count: &atomic.AtomicInt
    close_count: &atomic.AtomicInt
    cancel_pid: &atomic.AtomicInt
    cancel_secret: &atomic.AtomicInt
    tx_rollbacks: &atomic.AtomicInt
    ready: &atomic.AtomicBool
}

// MockCounters bundles the atomic counters required by MockConfig.
struct MockCounters {
    parse_count: atomic.AtomicInt
    close_count: atomic.AtomicInt
    cancel_pid: atomic.AtomicInt
    cancel_secret: atomic.AtomicInt
    tx_rollbacks: atomic.AtomicInt
    ready: atomic.AtomicBool
}

MockCounters.New(): MockCounters {
    return MockCounters(
        parse_count: atomic.AtomicInt.New(0),
        close_count: atomic.AtomicInt.New(0),
        cancel_pid: atomic.AtomicInt.New(0),
        cancel_secret: atomic.AtomicInt.New(0),
        tx_rollbacks: atomic.AtomicInt.New(0),
        ready: atomic.AtomicBool.New(false),
    )
}

MockCounters.Config(
    &self,
    auth_mode: int,
    password: str,
    max_accepts: int,
    notify_on_listen: bool,
): MockConfig from self, password {
    return MockConfig(
        auth_mode,
        password,
        max_accepts,
        notify_on_listen,
        parse_count: &self.parse_count,
        close_count: &self.close_count,
        cancel_pid: &self.cancel_pid,
        cancel_secret: &self.cancel_secret,
        tx_rollbacks: &self.tx_rollbacks,
        ready: &self.ready,
    )
}

// ReadExact reads exactly dst.Len() bytes from s or returns false on EOF/error.
MockReadExact(io: Io, s: &net.Stream, dst: mut []u8): bool {
    var got := 0
    for got < dst.Len() {
        n := s.Read(io, mut dst[got..]) else return false
        if n == 0 {
            return false
        }
        got += n
    }
    return true
}

// MockSendFrame sends a tagged PostgreSQL backend message `[tag, len32, body...]`.
MockSendFrame(io: Io, a: &Arena, s: &net.Stream, tag: u8, body: []u8): bool {
    var scratch := a.Sub() else return false
    defer scratch.Free()
    buf := scratch.BytesUninit(5 + body.Len()) else return false
    buf[0] = tag
    PutBe32(mut buf[..], 1, Trunc[u32](4 + body.Len()))
    if body.Len() > 0 {
        (mut buf[5..]).CopyFrom(body)
    }
    s.WriteAll(io, buf[..]) else return false
    return true
}

MockSendReady(io: Io, a: &Arena, s: &net.Stream, status: u8): bool {
    var b: [1]u8 = [status]
    return MockSendFrame(io, a, s, b'Z', &b)
}

MockSendCommandComplete(io: Io, a: &Arena, s: &net.Stream, tag: str): bool {
    var scratch := a.Sub() else return false
    defer scratch.Free()
    buf := scratch.BytesUninit(tag.Len() + 1) else return false
    (mut buf[0..tag.Len()]).CopyFrom(tag.AsBytes())
    buf[tag.Len()] = 0
    return MockSendFrame(io, a, s, b'C', buf[..])
}

MockSendError(io: Io, a: &Arena, s: &net.Stream, code: str, msg: str, constraint: str): bool {
    var scratch := a.Sub() else return false
    defer scratch.Free()
    var b := List[u8].New(&scratch)
    b.Push(b'V') else return false
    b.Extend(b"ERROR") else return false
    b.Push(0) else return false
    b.Push(b'C') else return false
    b.Extend(code.AsBytes()) else return false
    b.Push(0) else return false
    b.Push(b'M') else return false
    b.Extend(msg.AsBytes()) else return false
    b.Push(0) else return false
    if constraint.Len() > 0 {
        b.Push(b'n') else return false
        b.Extend(constraint.AsBytes()) else return false
        b.Push(0) else return false
    }
    b.Push(0) else return false
    return MockSendFrame(io, a, s, b'E', b.Done()[..])
}

MockSendParamStatus(io: Io, a: &Arena, s: &net.Stream, k: str, v: str): bool {
    var scratch := a.Sub() else return false
    defer scratch.Free()
    var b := List[u8].New(&scratch)
    b.Extend(k.AsBytes()) else return false
    b.Push(0) else return false
    b.Extend(v.AsBytes()) else return false
    b.Push(0) else return false
    return MockSendFrame(io, a, s, b'S', b.Done()[..])
}

MockSendNotification(io: Io, a: &Arena, s: &net.Stream, pid: i32, ch: str, payload: str): bool {
    var scratch := a.Sub() else return false
    defer scratch.Free()
    var b := List[u8].New(&scratch)
    var pbuf: [4]u8 = [0; 4]
    PutBe32(mut pbuf[..], 0, Trunc[u32](pid))
    b.Extend(&pbuf) else return false
    b.Extend(ch.AsBytes()) else return false
    b.Push(0) else return false
    b.Extend(payload.AsBytes()) else return false
    b.Push(0) else return false
    return MockSendFrame(io, a, s, b'A', b.Done()[..])
}

MockReadClientMsg(io: Io, a: &Arena, s: &net.Stream): ?(tag: u8, body: []u8) from a {
    var hdr: [5]u8 = [0; 5]
    if !MockReadExact(io, s, mut hdr[..]) {
        return none
    }
    tag := hdr[0]
    raw_len := int(GetBeI32(&hdr, 1))
    if raw_len < 4 || raw_len > 1_048_576 {
        return none
    }
    body_len := raw_len - 4
    buf := a.BytesUninit(body_len) else return none
    if body_len > 0 {
        if !MockReadExact(io, s, mut buf[..]) {
            return none
        }
    }
    return some((tag, body: buf[..]))
}

// MockHandleScram runs real RFC 7677 server-side SCRAM-SHA-256 verification (4096 iters)
// and also simulates hostile mutual-auth bypass / downgrade modes (11..17).
MockHandleScram(io: Io, a: &Arena, s: &net.Stream, password: str, mode: int): bool {
    // 1. Send AuthenticationSASL offering SCRAM-SHA-256
    var offer := List[u8].New(a)
    var code10: [4]u8 = [0, 0, 0, 10]
    offer.Extend(&code10) else return false
    offer.Extend(b"SCRAM-SHA-256") else return false
    offer.Push(0) else return false
    offer.Push(0) else return false
    if !MockSendFrame(io, a, s, b'R', offer.Done()[..]) {
        return false
    }

    // 2. Read SASLInitialResponse ('p')
    m1 := MockReadClientMsg(io, a, s) else return false
    if m1.tag != b'p' {
        return false
    }
    var pos := 0
    mech := ReadCStr(m1.body, mut pos) else return false
    if mech != "SCRAM-SHA-256" || pos + 4 > m1.body.Len() {
        return false
    }
    data_len := int(GetBeI32(m1.body, pos))
    pos += 4
    if data_len < 0 || pos + data_len > m1.body.Len() {
        return false
    }
    client_first := str.From(m1.body[pos..pos + data_len]) else return false
    if !client_first.StartsWith("n,,") {
        return false
    }
    client_first_bare := client_first[3..]
    r_pos := client_first_bare.Find(",r=") else return false
    client_nonce := client_first_bare[r_pos + 3..]

    if mode == 12 {
        // Hostile: premature AuthenticationOk right after client-first (skip 11+12).
        var ok0: [4]u8 = [0, 0, 0, 0]
        _ = MockSendFrame(io, a, s, b'R', &ok0)
        _ = MockSendReady(io, a, s, b'I')
        return false
    }
    if mode == 15 {
        // Hostile: downgrade mid-SCRAM to AuthenticationMD5Password (5).
        var c5: [8]u8 = [0, 0, 0, 5, 0x11, 0x22, 0x33, 0x44]
        _ = MockSendFrame(io, a, s, b'R', &c5)
        return false
    }
    if mode == 16 {
        // Hostile: downgrade mid-SCRAM to AuthenticationCleartextPassword (3).
        var c3: [4]u8 = [0, 0, 0, 3]
        _ = MockSendFrame(io, a, s, b'R', &c3)
        return false
    }
    if mode == 17 {
        // Hostile: premature ReadyForQuery ('Z') mid-SCRAM without finishing auth.
        _ = MockSendReady(io, a, s, b'I')
        return false
    }

    // 3. Build server-first-message
    var salt: [12]u8 = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12]
    salt_b64 := encoding.Base64Encode(a, &salt, encoding.Base64) else return false
    server_nonce := a.Fmt("{cn}ServerEntropy99", (cn: client_nonce)) else return false
    iters := 4096
    server_first := a.Fmt(
        "r={sn},s={sb},i={it}",
        (sn: server_nonce, sb: salt_b64, it: iters),
    ) else return false

    var cont := List[u8].New(a)
    var code11: [4]u8 = [0, 0, 0, 11]
    cont.Extend(&code11) else return false
    cont.Extend(server_first.AsBytes()) else return false
    if !MockSendFrame(io, a, s, b'R', cont.Done()[..]) {
        return false
    }

    // 4. Read client-final-message ('p')
    m2 := MockReadClientMsg(io, a, s) else return false
    if m2.tag != b'p' {
        return false
    }
    if mode == 13 {
        // Hostile: premature AuthenticationOk right after client-final (skip 12).
        var ok0: [4]u8 = [0, 0, 0, 0]
        _ = MockSendFrame(io, a, s, b'R', &ok0)
        _ = MockSendReady(io, a, s, b'I')
        return false
    }

    client_final := str.From(m2.body) else return false
    p_idx := client_final.Find(",p=") else return false
    without_proof := client_final[0..p_idx]
    proof_b64 := client_final[p_idx + 3..]
    got_proof := encoding.Base64Decode(a, proof_b64, encoding.Base64) else return false
    if got_proof.Len() != 32 {
        return false
    }

    // Derive SaltedPassword, ClientKey, StoredKey, ServerKey
    var salted: [32]u8 = [0; 32]
    crypto.Pbkdf2(
        crypto.HashKind.Sha256,
        password.AsBytes(),
        &salt,
        iters,
        mut salted[..],
    ) else return false
    client_key := crypto.Hmac256(&salted, b"Client Key")
    stored_key := hash.Sha256(&client_key)
    server_key := crypto.Hmac256(&salted, b"Server Key")

    auth_msg := a.Fmt(
        "{a},{b},{c}",
        (a: client_first_bare, b: server_first, c: without_proof),
    ) else return false
    client_sig := crypto.Hmac256(&stored_key, auth_msg.AsBytes())
    var recovered_key: [32]u8 = [0; 32]
    for i in 0..32 {
        recovered_key[i] = got_proof[i] ^ client_sig[i]
    }
    recovered_stored := hash.Sha256(&recovered_key)
    if !crypto.Equal(&recovered_stored, &stored_key) {
        _ = MockSendError(io, a, s, "28P01", "password authentication failed", "")
        return false
    }

    var server_sig := crypto.Hmac256(&server_key, auth_msg.AsBytes())
    if mode == 11 {
        server_sig[0] = server_sig[0] ^ 0xFF
    }
    v_b64 := encoding.Base64Encode(a, &server_sig, encoding.Base64) else return false
    server_final := a.Fmt("v={v}", (v: v_b64)) else return false

    var fin := List[u8].New(a)
    var code12: [4]u8 = [0, 0, 0, 12]
    fin.Extend(&code12) else return false
    fin.Extend(server_final.AsBytes()) else return false
    if !MockSendFrame(io, a, s, b'R', fin.Done()[..]) {
        return false
    }

    var ok0: [4]u8 = [0, 0, 0, 0]
    return MockSendFrame(io, a, s, b'R', &ok0)
}

// MockStmtMeta tracks column count (1 vs 2) per prepared statement name on the mock server.
struct MockStmtMeta {
    name: StmtNameBuf
    ncols: int
}

MockFindStmtCols(stmts: []MockStmtMeta, name: str): int {
    for i in 0..stmts.Len() {
        if stmts[i].name.Str() == name {
            return stmts[i].ncols
        }
    }
    return 2
}

MockSetStmtCols(stmts: mut List[MockStmtMeta], name: str, ncols: int) {
    items := stmts.ItemsMut()
    for i in 0..items.Len() {
        if items[i].name.Str() == name {
            items[i].ncols = ncols
            return
        }
    }
    stmts.Push(MockStmtMeta(name: StmtNameBuf.From(name), ncols)) else {}
}

MockHandleClient(h: &Heap, io: Io, s: net.Stream, cfg: MockConfig) {
    defer s.Close()
    var a := Arena.New(h) else return
    defer a.Free()

    // Read startup / SSLRequest / CancelRequest loop.
    var user: str = "postgres"
    for {
        var hdr: [8]u8 = [0; 8]
        if !MockReadExact(io, &s, mut hdr[..]) {
            return
        }
        pkt_len := int(GetBeI32(&hdr, 0))
        code := GetBe32(&hdr, 4)
        if code == PgSslRequestCode {
            var no: [1]u8 = [b'N']
            s.WriteAll(io, &no) else return
            continue
        }
        if code == PgCancelRequestCode {
            if pkt_len == 16 {
                var rest: [8]u8 = [0; 8]
                if MockReadExact(io, &s, mut rest[..]) {
                    cfg.cancel_pid.Store(i64(GetBeI32(&rest, 0)))
                    cfg.cancel_secret.Store(i64(GetBeI32(&rest, 4)))
                }
            }
            return
        }
        if code != PgProtocolVersion || pkt_len < 8 || pkt_len > 65536 {
            return
        }
        body := a.BytesUninit(pkt_len - 8) else return
        if body.Len() > 0 {
            if !MockReadExact(io, &s, mut body[..]) {
                return
            }
        }
        var pos := 0
        for pos < body.Len() {
            k := ReadCStr(body[..], mut pos) else break
            if k.Len() == 0 {
                break
            }
            v := ReadCStr(body[..], mut pos) else break
            if k == "user" {
                user = v
            }
        }
        break
    }

    // Authentication phase.
    if cfg.auth_mode == 14 {
        // Hostile: send ReadyForQuery ('Z') directly without AuthenticationOk!
        _ = MockSendReady(io, &a, &s, b'I')
        return
    }
    if cfg.auth_mode == 0 {
        var ok0: [4]u8 = [0, 0, 0, 0]
        if !MockSendFrame(io, &a, &s, b'R', &ok0) {
            return
        }
    } else if cfg.auth_mode == 3 {
        var c3: [4]u8 = [0, 0, 0, 3]
        if !MockSendFrame(io, &a, &s, b'R', &c3) {
            return
        }
        m := MockReadClientMsg(io, &a, &s) else return
        var p := 0
        got_pwd := ReadCStr(m.body, mut p) else return
        if got_pwd != cfg.password {
            _ = MockSendError(io, &a, &s, "28P01", "cleartext auth failed", "")
            return
        }
        var ok0: [4]u8 = [0, 0, 0, 0]
        if !MockSendFrame(io, &a, &s, b'R', &ok0) {
            return
        }
    } else if cfg.auth_mode == 5 {
        var c5: [8]u8 = [0, 0, 0, 5, 0x11, 0x22, 0x33, 0x44]
        if !MockSendFrame(io, &a, &s, b'R', &c5) {
            return
        }
        m := MockReadClientMsg(io, &a, &s) else return
        var p := 0
        got_pwd := ReadCStr(m.body, mut p) else return
        want := PgMd5Password(&a, user, cfg.password, c5[4..8]) else return
        if got_pwd != want {
            _ = MockSendError(io, &a, &s, "28P01", "md5 auth failed", "")
            return
        }
        var ok0: [4]u8 = [0, 0, 0, 0]
        if !MockSendFrame(io, &a, &s, b'R', &ok0) {
            return
        }
    } else if cfg.auth_mode >= 10 && cfg.auth_mode <= 17 {
        if !MockHandleScram(io, &a, &s, cfg.password, cfg.auth_mode) {
            return
        }
    }

    // Startup metadata + BackendKeyData + ReadyForQuery.
    if !MockSendParamStatus(io, &a, &s, "server_version", "17.12-sim") {
        return
    }
    if !MockSendParamStatus(io, &a, &s, "server_encoding", "UTF8") {
        return
    }
    var kd: [8]u8 = [0; 8]
    PutBe32(mut kd[..], 0, 4242)
    PutBe32(mut kd[..], 4, 998_877)
    if !MockSendFrame(io, &a, &s, b'K', &kd) {
        return
    }
    if !MockSendReady(io, &a, &s, b'I') {
        return
    }

    var tx_status: u8 = b'I'
    var bound_val: i32 = 1
    var bound_ncols := 2
    var res_fmt0: i16 = 0
    var skip_sync := false
    var stmts := List[MockStmtMeta].New(&a)

    for {
        var msg_a := a.Sub() else return
        defer msg_a.Free()
        msg := MockReadClientMsg(io, &msg_a, &s) else return
        if msg.tag == b'X' {
            return
        }
        if skip_sync {
            if msg.tag == b'S' {
                skip_sync = false
                if !MockSendReady(io, &msg_a, &s, tx_status) {
                    return
                }
            }
            continue
        }
        if msg.tag == b'Q' {
            var pos := 0
            sql := ReadCStr(msg.body, mut pos) else return
            if sql == "BAD_FRAME" {
                // Send malformed 'C' without NUL terminator followed by 'Z' to test tainting.
                if !MockSendFrame(io, &msg_a, &s, b'C', b"NO_NUL_TAG") {
                    return
                }
                if !MockSendReady(io, &msg_a, &s, tx_status) {
                    return
                }
            } else if sql.StartsWith("BEGIN") {
                tx_status = b'T'
                if !MockSendCommandComplete(io, &msg_a, &s, "BEGIN") {
                    return
                }
                if !MockSendReady(io, &msg_a, &s, tx_status) {
                    return
                }
            } else if sql == "COMMIT" {
                tx_status = b'I'
                if !MockSendCommandComplete(io, &msg_a, &s, "COMMIT") {
                    return
                }
                if !MockSendReady(io, &msg_a, &s, tx_status) {
                    return
                }
            } else if sql == "ROLLBACK" {
                _ = cfg.tx_rollbacks.Add(1)
                tx_status = b'I'
                if !MockSendCommandComplete(io, &msg_a, &s, "ROLLBACK") {
                    return
                }
                if !MockSendReady(io, &msg_a, &s, tx_status) {
                    return
                }
            } else if sql.StartsWith("SAVEPOINT") || sql.StartsWith("ROLLBACK TO") || sql.StartsWith("RELEASE") {
                if !MockSendCommandComplete(io, &msg_a, &s, "SAVEPOINT") {
                    return
                }
                if !MockSendReady(io, &msg_a, &s, tx_status) {
                    return
                }
            } else if sql.StartsWith("LISTEN") {
                if !MockSendCommandComplete(io, &msg_a, &s, "LISTEN") {
                    return
                }
                if cfg.notify_on_listen {
                    if !MockSendNotification(io, &msg_a, &s, 777, "events", "hello-sim") {
                        return
                    }
                }
                if !MockSendReady(io, &msg_a, &s, tx_status) {
                    return
                }
            } else if sql.StartsWith("UNLISTEN") {
                if !MockSendCommandComplete(io, &msg_a, &s, "UNLISTEN") {
                    return
                }
                if !MockSendReady(io, &msg_a, &s, tx_status) {
                    return
                }
            } else if sql == "ERR_UNIQUE" {
                if tx_status == b'T' {
                    tx_status = b'E'
                }
                if !MockSendError(io, &msg_a, &s, "23505", "duplicate key value", "users_pkey") {
                    return
                }
                if !MockSendReady(io, &msg_a, &s, tx_status) {
                    return
                }
            } else if sql.StartsWith("COPY") && sql.Has("FROM STDIN") {
                var gr: [7]u8 = [0, 0, 2, 0, 0, 0, 0]
                if !MockSendFrame(io, &msg_a, &s, b'G', &gr) {
                    return
                }
                var rows_copied := 0
                for {
                    var ca := msg_a.Sub() else return
                    defer ca.Free()
                    cm := MockReadClientMsg(io, &ca, &s) else return
                    if cm.tag == b'd' {
                        for b in cm.body {
                            if b == b'\n' {
                                rows_copied += 1
                            }
                        }
                    } else if cm.tag == b'c' {
                        tag := ca.Fmt("COPY {n}", (n: rows_copied)) else return
                        if !MockSendCommandComplete(io, &ca, &s, tag) {
                            return
                        }
                        if !MockSendReady(io, &ca, &s, tx_status) {
                            return
                        }
                        break
                    } else if cm.tag == b'f' {
                        if !MockSendError(io, &ca, &s, "57014", "COPY from stdin failed", "") {
                            return
                        }
                        if !MockSendReady(io, &ca, &s, tx_status) {
                            return
                        }
                        break
                    }
                }
            } else if sql.StartsWith("COPY") && sql.Has("TO STDOUT") {
                var hr: [7]u8 = [0, 0, 2, 0, 0, 0, 0]
                if !MockSendFrame(io, &msg_a, &s, b'H', &hr) {
                    return
                }
                if !MockSendFrame(io, &msg_a, &s, b'd', b"1,alpha\n") {
                    return
                }
                if !MockSendFrame(io, &msg_a, &s, b'd', b"2,beta\n") {
                    return
                }
                if !MockSendFrame(io, &msg_a, &s, b'c', b"") {
                    return
                }
                if !MockSendCommandComplete(io, &msg_a, &s, "COPY 2") {
                    return
                }
                if !MockSendReady(io, &msg_a, &s, tx_status) {
                    return
                }
            } else {
                if !MockSendCommandComplete(io, &msg_a, &s, "OK") {
                    return
                }
                if !MockSendReady(io, &msg_a, &s, tx_status) {
                    return
                }
            }
        } else if msg.tag == b'P' {
            var pos := 0
            sname := ReadCStr(msg.body, mut pos) else return
            sql := ReadCStr(msg.body, mut pos) else return
            ncols := if sql.Has("ONE_COL") { 1 } else { 2 }
            MockSetStmtCols(mut stmts, sname, ncols)
            _ = cfg.parse_count.Add(1)
            if !MockSendFrame(io, &msg_a, &s, b'1', b"") {
                return
            }
        } else if msg.tag == b'C' {
            _ = cfg.close_count.Add(1)
            if !MockSendFrame(io, &msg_a, &s, b'3', b"") {
                return
            }
        } else if msg.tag == b'D' {
            var dcols := 2
            if msg.body.Len() >= 2 {
                var dpos := 1
                sname := ReadCStr(msg.body, mut dpos) else { "" }
                dcols = MockFindStmtCols(stmts.Items(), sname)
            }
            // ParameterDescription (0 params)
            var pd: [2]u8 = [0, 0]
            if !MockSendFrame(io, &msg_a, &s, b't', &pd) {
                return
            }
            // RowDescription: 1 col ("val" int4) or 2 cols ("val" int4, "label" text)
            var rd := List[u8].New(&msg_a)
            var nc: [2]u8 = [0, Trunc[u8](dcols)]
            rd.Extend(&nc) else return
            rd.Extend(b"val") else return
            rd.Push(0) else return
            var c0meta: [18]u8 = [0; 18]
            PutBe32(mut c0meta[..], 6, OidInt4)
            PutBe16(mut c0meta[..], 10, 4)
            rd.Extend(&c0meta) else return
            if dcols == 2 {
                rd.Extend(b"label") else return
                rd.Push(0) else return
                var c1meta: [18]u8 = [0; 18]
                PutBe32(mut c1meta[..], 6, OidText)
                PutBe16(mut c1meta[..], 10, 0xFFFF)
                rd.Extend(&c1meta) else return
            }
            if !MockSendFrame(io, &msg_a, &s, b'T', rd.Done()[..]) {
                return
            }
        } else if msg.tag == b'B' {
            var pos := 0
            _ = ReadCStr(msg.body, mut pos) else return      // portal
            sname := ReadCStr(msg.body, mut pos) else return // stmt
            bound_ncols = MockFindStmtCols(stmts.Items(), sname)
            if pos + 2 > msg.body.Len() {
                return
            }
            nf := int(GetBe16(msg.body, pos))
            pos += 2 + nf * 2
            if pos + 2 > msg.body.Len() {
                return
            }
            np := int(GetBe16(msg.body, pos))
            pos += 2
            bound_val = 1
            for pi in 0..np {
                if pos + 4 > msg.body.Len() {
                    return
                }
                plen := int(GetBeI32(msg.body, pos))
                pos += 4
                if plen > 0 {
                    if pi == 0 && plen == 4 && pos + 4 <= msg.body.Len() {
                        bound_val = GetBeI32(msg.body, pos)
                    }
                    pos += plen
                }
            }
            res_fmt0 = 0
            if pos + 2 <= msg.body.Len() {
                nrf := int(GetBe16(msg.body, pos))
                pos += 2
                if nrf >= 1 && pos + 2 <= msg.body.Len() {
                    res_fmt0 = GetBeI16(msg.body, pos)
                }
            }
            if !MockSendFrame(io, &msg_a, &s, b'2', b"") {
                return
            }
        } else if msg.tag == b'E' {
            if bound_val == -999 {
                if tx_status == b'T' {
                    tx_status = b'E'
                }
                if !MockSendError(
                    io,
                    &msg_a,
                    &s,
                    "23505",
                    "simulated constraint failure",
                    "sim_uniq",
                ) {
                    return
                }
                skip_sync = true
                continue
            }
            if bound_val >= -910 && bound_val <= -901 {
                if !MockResult(io, &msg_a, &s, bound_val, res_fmt0) {
                    return
                }
                continue
            }
            // Send 1 DataRow matching bound_ncols (1 or 2 columns).
            var dr := List[u8].New(&msg_a)
            var nc: [2]u8 = [0, Trunc[u8](bound_ncols)]
            dr.Extend(&nc) else return
            out_v := bound_val * 2
            if res_fmt0 == 1 {
                var b4: [8]u8 = [0; 8]
                PutBe32(mut b4[..], 0, 4)
                PutBe32(mut b4[..], 4, Trunc[u32](out_v))
                dr.Extend(&b4) else return
            } else {
                vs := msg_a.Fmt("{v}", (v: out_v)) else return
                var l4: [4]u8 = [0; 4]
                PutBe32(mut l4[..], 0, Trunc[u32](vs.Len()))
                dr.Extend(&l4) else return
                dr.Extend(vs.AsBytes()) else return
            }
            if bound_ncols == 2 {
                var l2: [4]u8 = [0, 0, 0, 2]
                dr.Extend(&l2) else return
                dr.Extend(b"ok") else return
            }
            if !MockSendFrame(io, &msg_a, &s, b'D', dr.Done()[..]) {
                return
            }
            if !MockSendCommandComplete(io, &msg_a, &s, "SELECT 1") {
                return
            }
        } else if msg.tag == b'S' {
            if !MockSendReady(io, &msg_a, &s, tx_status) {
                return
            }
        }
    }
}

MockServerLoop(h: &Heap, io: Io, addr: str, cfg: MockConfig) {
    l := net.Listen(io, addr) else return
    defer l.Close()
    cfg.ready.Store(true)
    scope sc := io.Scope() {
        for _ in 0..cfg.max_accepts {
            st := l.Accept(io) else break
            sc.go MockHandleClient(h, io, st, cfg)
        }
    }
}

WaitReady(io: Io, ready: &atomic.AtomicBool) {
    for !ready.Load() {
        io.Sleep(time.Millis(1)) else return
    }
}
