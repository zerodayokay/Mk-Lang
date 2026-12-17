// Why: RetryTokenKey.Redeem refuses every token issued at or before the
// floor it raises when its table is full. If the table were smaller than the
// handshakes a server keeps in flight, redemptions by fast clients would
// raise the floor past the issue time of a slow client's token it never
// redeemed, and the server would answer that client INVALID_TOKEN.
//
// What: tests for Redeem under the default Config's load: a token survives
// up to RetryRedeemCap other redemptions between its issue and its use, a
// slow client's token stays valid under a sustained 1,000 redemptions per
// second past the token lifetime, every replay is still refused after the
// table has turned over many times, and beyond the table's reach Redeem
// fails closed.
//
// How: tokens are made with MakeRetryToken over a std.sim Io at chosen issue
// times in simulated nanoseconds and redeemed at chosen times, from distinct
// IPv4 and IPv6 client addresses.

import std.net
import std.sim

RlV4(d: u16, port: u16): net.Addr {
    return net.Addr(
        ip: [192, 0, Trunc[u8](d >> 8), Trunc[u8](d), 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0],
        port,
        v6: false,
    )
}

RlV6(d: u16, port: u16): net.Addr {
    return net.Addr(
        ip: [0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, Trunc[u8](d >> 8), Trunc[u8](d)],
        port,
        v6: true,
    )
}

RlValid(r: RetryTokenResult): bool {
    return match r {
        .Valid { true }
        _ { false }
    }
}

RlInvalid(r: RetryTokenResult): bool {
    return match r {
        .InvalidRetry { true }
        _ { false }
    }
}

// Makes a token for cli issued at at_ns and redeems it at use_ns, asserting
// it is valid once and refused when presented again.
RlRedeemOnce(io: Io, key: mut RetryTokenKey, cli: &net.Addr, odcid: &Cid, at_ns: i64, use_ns: i64) {
    var tok: [MaxRetryTokenLen]u8 = [0; MaxRetryTokenLen]
    n := MakeRetryToken(io, &key, cli, odcid, at_ns, mut tok)
    Assert(n > 0)
    Assert(RlValid(key.Redeem(tok[0..n], cli, use_ns, RetryTokenMaxAgeNs)))
    Assert(RlInvalid(key.Redeem(tok[0..n], cli, use_ns, RetryTokenMaxAgeNs)))
}

test "the redeemed Retry token table holds every handshake the default Config keeps in flight" {
    Assert(RetryRedeemCap >= DefaultConfig.half_open)
}

test "a slow client's Retry token survives fast redemptions during its round trip" (sys: &System) {
    var clk := try sim.Sim.New(sys.arena, 1)
    defer clk.Free()
    io := clk.Io()
    odcid := CidFromSlice(b"\x01\x02\x03\x04\x05\x06\x07\x08")
    ms: i64 = 1_000_000
    // Round trips of 300 ms and 900 ms under 1,000 handshakes a second of
    // 20 ms clients, from IPv4 and IPv6 addresses.
    rtts: [2]i64 = [300, 900]
    for v in 0..2 {
        for r in 0..2 {
            var key := try RetryTokenKey.New(io)
            base: i64 = 100_000_000_000
            slow_cli := if v == 0 { RlV4(1, 1111) } else { RlV6(1, 1111) }
            var slow: [MaxRetryTokenLen]u8 = [0; MaxRetryTokenLen]
            slow_n := MakeRetryToken(io, &key, &slow_cli, &odcid, base, mut slow)
            Assert(slow_n > 0)
            for i in 1..rtts[r] {
                fast_cli := if v == 0 { RlV4(
                    Trunc[u16](2 + i),
                    2222,
                ) } else { RlV6(Trunc[u16](2 + i), 2222) }
                at := base + i64(i) * ms
                RlRedeemOnce(io, mut key, &fast_cli, &odcid, at, at + 20 * ms)
            }
            Assert(key.seen_n <= RetryRedeemCap)
            use := base + rtts[r] * ms
            Assert(RlValid(key.Redeem(slow[0..slow_n], &slow_cli, use, RetryTokenMaxAgeNs)))
            Assert(RlInvalid(key.Redeem(slow[0..slow_n], &slow_cli, use + 1, RetryTokenMaxAgeNs)))
            key.Wipe()
        }
    }
}

test "an unredeemed Retry token survives a full table of redemptions of its own clock tick" (sys: &System) {
    var clk := try sim.Sim.New(sys.arena, 1)
    defer clk.Free()
    io := clk.Io()
    var key := try RetryTokenKey.New(io)
    defer key.Wipe()
    odcid := CidFromSlice(b"\x01\x02\x03\x04\x05\x06\x07\x08")
    t: i64 = 200_000_000_000
    b := RlV4(4, 4444)
    var toks: [3][MaxRetryTokenLen]u8 = [[0; MaxRetryTokenLen]; 3]
    var toks_n: [3]int = [0; 3]
    for k in 0..3 {
        toks_n[k] = MakeRetryToken(io, &key, &b, &odcid, t, mut toks[k])
        Assert(toks_n[k] > 0)
    }
    // As many handshakes as the default Config keeps in flight, all of tick t.
    half_open := DefaultConfig.half_open
    for i in 0..half_open {
        a := RlV4(Trunc[u16](100 + i), 3333)
        RlRedeemOnce(io, mut key, &a, &odcid, t, t + 1)
    }
    Assert(!key.has_floor)
    Assert(RlValid(key.Redeem(toks[0][0..toks_n[0]], &b, t + 2, RetryTokenMaxAgeNs)))
    Assert(RlInvalid(key.Redeem(toks[0][0..toks_n[0]], &b, t + 2, RetryTokenMaxAgeNs)))
    // Fill the table with tokens of tick t.
    for i in half_open + 1..RetryRedeemCap {
        a := RlV4(Trunc[u16](100 + i), 3333)
        RlRedeemOnce(io, mut key, &a, &odcid, t, t + 1)
    }
    Assert(key.seen_n == RetryRedeemCap && !key.has_floor)
    // The table is full of tokens of tick t: this one is valid, is not
    // stored, and the floor rises to t.
    Assert(RlValid(key.Redeem(toks[1][0..toks_n[1]], &b, t + 2, RetryTokenMaxAgeNs)))
    Assert(key.has_floor && key.floor_ns == t)
    Assert(RlInvalid(key.Redeem(toks[1][0..toks_n[1]], &b, t + 3, RetryTokenMaxAgeNs)))
    Assert(RlInvalid(key.Redeem(toks[0][0..toks_n[0]], &b, t + 3, RetryTokenMaxAgeNs)))
    // Past the table's reach Redeem fails closed: a token of tick t that was
    // never redeemed is refused, not accepted twice.
    Assert(RlInvalid(key.Redeem(toks[2][0..toks_n[2]], &b, t + 3, RetryTokenMaxAgeNs)))
    Assert(RlValid(VerifyRetryToken(&key, toks[2][0..toks_n[2]], &b, t + 3, RetryTokenMaxAgeNs)))
    Assert(key.seen_n == RetryRedeemCap)
}

test "slow clients' Retry tokens stay valid under 1,000 redemptions a second past the token lifetime" (sys: &System) {
    var clk := try sim.Sim.New(sys.arena, 1)
    defer clk.Free()
    io := clk.Io()
    var key := try RetryTokenKey.New(io)
    defer key.Wipe()
    odcid := CidFromSlice(b"\xaa\xbb\xcc\xdd\xee\xff\x00\x11")
    ms: i64 = 1_000_000
    base: i64 = 300_000_000_000
    // 12 s at one fast handshake per ms (20 ms round trip), and a slow
    // client every 100 ms whose token is redeemed 300 ms after its issue.
    steps := 12_000
    var slow: [4][MaxRetryTokenLen]u8 = [[0; MaxRetryTokenLen]; 4]
    var slow_n: [4]int = [0; 4]
    var slow_cli: [4]net.Addr = [RlV4(0, 0); 4]
    var slow_ok := 0
    for i in 0..steps {
        now := base + i64(i) * ms
        // The slow token issued 300 ms ago comes back now.
        if i >= 300 && (i - 300) % 100 == 0 {
            s := ((i - 300) / 100) % 4
            Assert(RlValid(key.Redeem(
                slow[s][0..slow_n[s]],
                &slow_cli[s],
                now,
                RetryTokenMaxAgeNs,
            )))
            Assert(RlInvalid(key.Redeem(
                slow[s][0..slow_n[s]],
                &slow_cli[s],
                now,
                RetryTokenMaxAgeNs,
            )))
            slow_ok += 1
        }
        if i % 100 == 0 {
            s := (i / 100) % 4
            slow_cli[s] = if (i / 100) % 2 == 0 { RlV4(
                Trunc[u16](i / 100),
                5555,
            ) } else { RlV6(Trunc[u16](i / 100), 5555) }
            slow_n[s] = MakeRetryToken(io, &key, &slow_cli[s], &odcid, now, mut slow[s])
            Assert(slow_n[s] > 0)
        }
        fast_cli := if i % 2 == 0 { RlV4(Trunc[u16](i), 6666) } else { RlV6(Trunc[u16](i), 6666) }
        RlRedeemOnce(io, mut key, &fast_cli, &odcid, now, now + 20 * ms)
        Assert(key.seen_n <= RetryRedeemCap)
    }
    // Slow tokens come back at 300 ms, 400 ms, ..., 11,900 ms.
    Assert(slow_ok == 117)
    Assert(key.seen_n == RetryRedeemCap)
}

test "every Retry token replay is refused after the redeemed-token table turns over" (sys: &System) {
    var clk := try sim.Sim.New(sys.arena, 1)
    defer clk.Free()
    io := clk.Io()
    var key := try RetryTokenKey.New(io)
    defer key.Wipe()
    odcid := CidFromSlice(b"\x10\x20\x30\x40")
    ms: i64 = 1_000_000
    base: i64 = 400_000_000_000
    total := 3 * RetryRedeemCap + 17
    var first: [64][MaxRetryTokenLen]u8 = [[0; MaxRetryTokenLen]; 64]
    var first_n: [64]int = [0; 64]
    var first_cli: [64]net.Addr = [RlV4(0, 0); 64]
    var last: [64][MaxRetryTokenLen]u8 = [[0; MaxRetryTokenLen]; 64]
    var last_n: [64]int = [0; 64]
    var last_cli: [64]net.Addr = [RlV4(0, 0); 64]
    for i in 0..total {
        cli := if i % 2 == 0 { RlV4(Trunc[u16](i), 7000) } else { RlV6(Trunc[u16](i), 7000) }
        // Issue times interleave: odd tokens were issued 5 ms before even ones.
        at := base + i64(i) * ms - (if i % 2 == 1 { 5 * ms } else { 0 })
        var tok: [MaxRetryTokenLen]u8 = [0; MaxRetryTokenLen]
        n := MakeRetryToken(io, &key, &cli, &odcid, at, mut tok)
        Assert(n > 0)
        use := base + i64(i) * ms + 30 * ms
        Assert(RlValid(key.Redeem(tok[0..n], &cli, use, RetryTokenMaxAgeNs)))
        Assert(RlInvalid(key.Redeem(tok[0..n], &cli, use, RetryTokenMaxAgeNs)))
        Assert(key.seen_n <= RetryRedeemCap)
        if i < 64 {
            (mut first[i][0..n]).CopyFrom(tok[0..n])
            first_n[i] = n
            first_cli[i] = cli
        }
        if i >= total - 64 {
            j := i - (total - 64)
            (mut last[j][0..n]).CopyFrom(tok[0..n])
            last_n[j] = n
            last_cli[j] = cli
        }
    }
    Assert(key.seen_n == RetryRedeemCap)
    end := base + i64(total) * ms + 40 * ms
    for j in 0..64 {
        Assert(RlInvalid(key.Redeem(
            first[j][0..first_n[j]],
            &first_cli[j],
            end,
            RetryTokenMaxAgeNs,
        )))
        Assert(RlInvalid(key.Redeem(last[j][0..last_n[j]], &last_cli[j], end, RetryTokenMaxAgeNs)))
    }
    Assert(key.seen_n == RetryRedeemCap)
}
