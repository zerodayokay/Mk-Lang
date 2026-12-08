// Why: a QUIC endpoint draws Retry-token nonces, PATH_CHALLENGE data and
// stateless-reset filler from crypto.Random. When the random source fails
// (a cancelled scope, an Io with no OS behind it) the buffer is not random,
// so sealing or sending it would reuse an AES-GCM nonce or a guessable
// challenge.
//
// What: tests that MakeRetryToken, WriteStatelessReset, PathState.OnPacket and
// PathState.OnResponse refuse to produce output from a failed draw, leave
// their state as it was, and work again once the source does.
//
// How: the failing source is an Io over core.InertIo (every entry answers
// Other) and a std.sim Io inside a cancelled scope; the working source is the
// std.sim Io outside it.

import std.core
import std.net
import std.raw
import std.sim
import std.time

RfZero8(d: &[8]u8): bool {
    for i in 0..8 {
        if d[i] != 0 {
            return false
        }
    }
    return true
}

RfEq8(a: &[8]u8, b: &[8]u8): bool {
    for i in 0..8 {
        if a[i] != b[i] {
            return false
        }
    }
    return true
}

RfSameNonce(a: []u8, b: []u8): bool {
    for i in 1..13 {
        if a[i] != b[i] {
            return false
        }
    }
    return true
}

RfV4(d: u8, port: u16): net.Addr {
    return net.Addr(ip: [192, 0, 2, d, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0], port: port, v6: false)
}

RfInert(): Io {
    return core.MakeIo(raw.Of(&core.InertIo), 0)
}

test "MakeRetryToken writes nothing when the nonce cannot be drawn" (sys: &System) {
    var clk := try sim.Sim.New(sys.arena, 1)
    defer clk.Free()
    io := clk.Io()
    var key := try RetryTokenKey.New(io)
    defer key.Wipe()
    cli := RfV4(10, 4433)
    odcid := CidFromSlice(b"\x83\x94\xc8\xf0\x3e\x51\x57\x08")
    now_ns := InstantNanos(time.Now(io))

    var out: [MaxRetryTokenLen]u8 = [0xee; MaxRetryTokenLen]
    inert := RfInert()
    Assert(MakeRetryToken(inert, &key, &cli, &odcid, now_ns, mut out) == 0)
    Assert(MakeRetryToken(inert.NoCancel(), &key, &cli, &odcid, now_ns, mut out) == 0)
    var in_scope := -1
    scope s := io.Scope() {
        s.Cancel()
        in_scope = MakeRetryToken(io, &key, &cli, &odcid, now_ns, mut out)
    }
    Assert(in_scope == 0)

    // Once the source works, tokens are made again, each with its own nonce,
    // and they verify.
    var t1: [MaxRetryTokenLen]u8 = [0; MaxRetryTokenLen]
    var t2: [MaxRetryTokenLen]u8 = [0; MaxRetryTokenLen]
    n1 := MakeRetryToken(io, &key, &cli, &odcid, now_ns, mut t1)
    n2 := MakeRetryToken(io, &key, &cli, &odcid, now_ns, mut t2)
    Assert(n1 > 0 && n1 == n2)
    Assert(!RfSameNonce(t1[0..n1], t2[0..n2]))
    match VerifyRetryToken(&key, t1[0..n1], &cli, now_ns, RetryTokenMaxAgeNs) {
        .Valid(odcid: got) { Assert(CidEqual(&got, &odcid)) }
        _ { Assert(false) }
    }
}

test "two tokens made while the source fails never share a nonce" (sys: &System) {
    var clk := try sim.Sim.New(sys.arena, 1)
    defer clk.Free()
    io := clk.Io()
    var key := try RetryTokenKey.New(io)
    defer key.Wipe()
    cli := RfV4(10, 4433)
    odcid := CidFromSlice(b"\x01\x02\x03\x04\x05\x06\x07\x08")
    var t1: [MaxRetryTokenLen]u8 = [0; MaxRetryTokenLen]
    var t2: [MaxRetryTokenLen]u8 = [0; MaxRetryTokenLen]
    n1 := MakeRetryToken(RfInert(), &key, &cli, &odcid, 1, mut t1)
    n2 := MakeRetryToken(RfInert(), &key, &cli, &odcid, 2, mut t2)
    Assert(n1 == 0 || n2 == 0 || !RfSameNonce(t1[0..n1], t2[0..n2]))
}

test "WriteStatelessReset writes nothing when the filler cannot be drawn" (sys: &System) {
    var clk := try sim.Sim.New(sys.arena, 1)
    defer clk.Free()
    io := clk.Io()
    var token: [16]u8 = [0x5a; 16]
    var out: [64]u8 = [0; 64]
    inert := RfInert()
    Assert(WriteStatelessReset(inert, mut out, &token, 60) == 0)
    Assert(WriteStatelessReset(inert.NoCancel(), mut out, &token, 60) == 0)
    var in_scope := -1
    scope s := io.Scope() {
        s.Cancel()
        in_scope = WriteStatelessReset(io, mut out, &token, 60)
    }
    Assert(in_scope == 0)
    n := WriteStatelessReset(io, mut out, &token, 60)
    Assert(n == 42)
    Assert(out[0] & 0xc0 == 0x40)
}

// Feeds ps one non-probing 1200-byte packet from `to` and returns its step.
RfStep(ps: mut PathState, io: Io, to: net.Addr, pn: i64, now: time.Instant): PathStep {
    return ps.OnPacket(io, to, 1200, pn, true, time.Millis(100), now)
}

test "a migration whose challenge cannot be drawn does not start and leaves no trace" (sys: &System) {
    var clk := try sim.Sim.New(sys.arena, 1)
    defer clk.Free()
    io := clk.Io()
    now := time.Now(io)
    a1 := RfV4(1, 5000)
    a2 := RfV4(2, 5001)
    inert := RfInert()

    // Table: the failing Io in its three shapes.
    for k in 0..3 {
        var ps := PathState.New(a1)
        ps.SetValidated(a1)
        var step := PathStep.Same
        if k == 0 {
            step = RfStep(mut ps, inert, a2, 3, now)
        } else if k == 1 {
            step = RfStep(mut ps, inert.NoCancel(), a2, 3, now)
        } else {
            scope s := io.Scope() {
                s.Cancel()
                step = RfStep(mut ps, io, a2, 3, now)
            }
        }
        Assert(step == PathStep.Probe)
        Assert(AddrEqual(&ps.Destination(), &a1))
        Assert(ps.TakeNewChallenge().IsNone())
        Assert(ps.TakeOldChallenge().IsNone())
        Assert(ps.Due().IsNone())
        Assert(ps.Allowance(a2) == 0)

        // The failure neither consumed the packet number nor started the
        // 3*PTO rate limit: the same packet with a working source migrates.
        Assert(RfStep(mut ps, io, a2, 3, now) == PathStep.Migrated)
        nch := ps.TakeNewChallenge().Must()
        och := ps.TakeOldChallenge().Must()
        Assert(!RfZero8(&nch.data) && !RfZero8(&och.data))
        Assert(AddrEqual(&nch.to, &a2) && AddrEqual(&och.to, &a1))
    }
}

test "a 1200-byte reprobe whose challenge cannot be drawn keeps the old challenge" (sys: &System) {
    var clk := try sim.Sim.New(sys.arena, 1)
    defer clk.Free()
    io := clk.Io()
    now := time.Now(io)
    pto := time.Millis(100)
    a1 := RfV4(1, 5000)
    a2 := RfV4(2, 5001)
    inert := RfInert()

    for k in 0..3 {
        var ps := PathState.New(a1)
        ps.SetValidated(a1)
        Assert(RfStep(mut ps, io, a2, 3, now) == PathStep.Migrated)
        nch := ps.TakeNewChallenge().Must()
        ps.MarkNewChallengeSent(false)
        due := ps.Due().Must()

        var res := (validated: true, ip_changed: true, reverted: true)
        if k == 0 {
            res = ps.OnResponse(inert, &nch.data, pto, now)
        } else if k == 1 {
            res = ps.OnResponse(inert.NoCancel(), &nch.data, pto, now)
        } else {
            scope s := io.Scope() {
                s.Cancel()
                res = ps.OnResponse(io, &nch.data, pto, now)
            }
        }
        Assert(!res.validated && !res.ip_changed && !res.reverted)
        // No challenge is owed: nothing all-zero goes on the wire.
        Assert(ps.TakeNewChallenge().IsNone())
        Assert(AddrEqual(&ps.ValidatedAddr(), &a1))
        Assert(AddrEqual(&ps.Destination(), &a2))
        Assert(ps.Due().Must().Since(due).Nanos() == 0)

        // A PTO re-sends the challenge the peer already answered, unchanged.
        ps.OnPto()
        again := ps.TakeNewChallenge().Must()
        Assert(RfEq8(&again.data, &nch.data))
        ps.MarkNewChallengeSent(false)

        // With a working source the answer starts the 1200-byte reprobe.
        res2 := ps.OnResponse(io, &nch.data, pto, now)
        Assert(!res2.validated && !res2.reverted)
        nch2 := ps.TakeNewChallenge().Must()
        Assert(!RfZero8(&nch2.data) && !RfEq8(&nch2.data, &nch.data))
        ps.MarkNewChallengeSent(true)
        res3 := ps.OnResponse(io, &nch2.data, pto, now)
        Assert(res3.validated)
        Assert(AddrEqual(&ps.ValidatedAddr(), &a2))
    }
}
