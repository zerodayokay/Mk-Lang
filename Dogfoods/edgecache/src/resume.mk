// Why: a gateway that rotates ticket keys should know when the next
// request will resume and which client identity reached its origin.
// What: two authenticated exchanges with a simulated TLS 1.3 origin.
// How: use separate, explicit trust anchors. Verify an application byte,
// the server name and the authenticated client subject on both rounds.
// The fixture network and its clock are private to this command.

import std.crypto
import std.encoding
import std.net
import std.sim
import std.time
import std.tls
import std.x509

const OriginName = "api.example.test"
const OriginAddress = "127.0.0.1:8443"

error NoSession
error BadPeer
type ResumeError = NoSession | BadPeer | BadIdentity | crypto.EntropyUnavailable | OutOfMemory | Canceled

Resume(sys: &System, dir: str, mode: str): int {
    if mode != "keep" && mode != "rotate" && mode != "retire" && mode != "expire" && mode != "clear" {
        return Refuse(sys, "choose keep, rotate, retire, expire or clear")
    }
    resumed := ResumeOrigin(sys, dir, mode) else e {
        reason := match e {
            crypto.EntropyUnavailable { "no local random source" }
            BadIdentity { "invalid fixture or client certificate" }
            BadPeer { "identity or response changed" }
            NoSession { "missing or unexpected session" }
            OutOfMemory { "out of memory" }
            Canceled { "cancelled" }
        }
        return Refuse(sys, reason)
    }
    second := if resumed { "resumed" } else { "full" }
    sys.Print(
        "{mode} first full second {second} client identity matched twice\n",
        (mode, second),
    ) else return 1
    return 0
}

ReadFixture(a: &Arena, io: Io, dir: str, file: str): BadIdentity!str from a {
    path := a.Fmt("{dir}/{file}", (dir, file)) else fail BadIdentity
    return Load(a, io, path) else fail BadIdentity
}

Chain(a: &Arena, io: Io, dir: str, file: str): BadIdentity![]x509.Certificate from a {
    text := try ReadFixture(a, io, dir, file)
    list := x509.ParsePem(a, text) else fail BadIdentity
    if list.Len() == 0 { fail BadIdentity }
    return list.Done()[..]
}

Key(a: &Arena, io: Io, dir: str, file: str): BadIdentity!crypto.PrivateKey {
    text := try ReadFixture(a, io, dir, file)
    blocks := encoding.ParsePem(a, text) else fail BadIdentity
    if blocks.Len() != 1 || blocks[0].label != "PRIVATE KEY" { fail BadIdentity }
    return crypto.ParsePrivateKey(blocks[0].der) else fail BadIdentity
}

ResumeOrigin(sys: &System, dir: str, mode: str): ResumeError!bool {
    var scratch := try sys.arena.Sub()
    defer scratch.Free()
    a := &scratch
    server_ca := x509.Pool.New(try Chain(a, sys.io, dir, "server-ca.pem"))
    client_ca := x509.Pool.New(try Chain(a, sys.io, dir, "client-ca.pem"))
    server_chain := try Chain(a, sys.io, dir, "server.pem")
    client_chain := try Chain(a, sys.io, dir, "client.pem")
    server_key := try Key(a, sys.io, dir, "server.key")
    client_key := try Key(a, sys.io, dir, "client.key")
    var world := try sim.Sim.New(a, 303)
    defer world.Free()
    io := world.Io()
    x509.VerifyClient(a, io, client_chain, &client_ca, time.Wall(io)) else fail BadIdentity

    // The ticket secrets are fresh on every run and never leave memory.
    var material: [32]u8 = [0; 32]
    defer crypto.Wipe(mut material)
    try crypto.RandomNative(sys.io, mut material)
    var previous := [tls.TicketKey.FromBytes(material)]
    defer previous[0].Wipe()
    crypto.Wipe(mut material)
    var next := try tls.TicketKey.New(sys.io)
    defer next.Wipe()

    ids := [tls.CertIdentity(chain: server_chain, key: tls.SigningKey.Standard(key: &server_key))]
    var server := tls.DefaultConfig
    server.cert_identities = &ids
    server.client_cas = some(&client_ca)
    server.require_client_cert = true
    server.ticket_lifetime = time.Seconds(60)
    server.ticket_keys = &previous
    var client := tls.DefaultConfig
    client.roots = some(&server_ca)
    client.resume = true
    client.client_identity = some(tls.CertIdentity(
        chain: client_chain, key: tls.SigningKey.Standard(key: &client_key),
    ))
    listener := net.Listen(io, OriginAddress) else fail BadPeer
    defer listener.Close()
    var cache := try Request(sys.heap, io, &listener, &server, &client, false)
    defer cache.Wipe()
    if mode == "rotate" || mode == "retire" {
        server.tickets = some(&next)
        if mode == "retire" { server.ticket_keys = previous[..0] }
    }
    if mode == "expire" { world.Advance(time.Seconds(65)) }
    if mode == "clear" { cache.Wipe() }
    client.session = some(&cache)
    resume := mode == "keep" || mode == "rotate"
    var replacement := try Request(sys.heap, io, &listener, &server, &client, resume)
    replacement.Wipe()
    return resume
}

// Return the ticket only after the peer has accepted the same client.
// The first read processes any post-handshake ticket before the reply.
Request(
    h: &Heap, io: Io, listener: &net.Listener, server: &tls.Config, client: &tls.Config,
    expected_resume: bool,
): ResumeError!tls.Session {
    var accepted := false
    var cache := tls.Session.Empty()
    onerr cache.Wipe()
    scope exchange := io.Scope() {
        exchange.CancelAfter(time.Seconds(20))
        exchange.go ServeRequest(h, io, listener, server, expected_resume, mut accepted)
        socket := net.Dial(io, OriginAddress) else fail BadPeer
        conn := socket.Conn()
        session := tls.Client(h, io, conn, client, OriginName) else {
            conn.Abandon()
            fail BadPeer
        }
        onerr session.Abandon()
        if session.ServerName() != OriginName || session.Resumed() != expected_resume {
            fail NoSession
        }
        if !expected_resume && session.PeerCertSubject() != "CN=api.example.test" {
            fail BadPeer
        }
        session.WriteAll(io, b"G") else fail BadPeer
        var reply: [1]u8 = [0; 1]
        n := session.Read(io, mut reply) else fail BadPeer
        if n != 1 || reply[0] != b'K' { fail BadPeer }
        cache = (try session.Session(io)) else fail NoSession
        session.Close(io) else fail BadPeer
    }
    if !accepted { fail BadPeer }
    return cache
}

ServeRequest(
    h: &Heap, io: Io, listener: &net.Listener, server: &tls.Config,
    expected_resume: bool, accepted: mut bool,
) {
    socket := listener.Accept(io) else return
    conn := socket.Conn()
    session := tls.Server(h, io, conn, server) else {
        conn.Abandon()
        return
    }
    var req: [1]u8 = [0; 1]
    n := session.Read(io, mut req) else { 0 }
    if n == 1 && req[0] == b'G' && session.ServerName() == OriginName &&
        session.PeerCertSubject() == "CN=device-42.client.test" && session.Resumed() == expected_resume {
        session.WriteAll(io, b"K") else {
            session.Abandon()
            return
        }
        // Wait for the client to finish before releasing the server
        // transport, so its close notification still has a reader.
        tail := session.Read(io, mut req) else { -1 }
        *accepted = tail == 0
    }
    session.Close(io) else { session.Abandon() }
}
