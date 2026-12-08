// Why: Endpoint.Listen draws the stateless-reset static key, the demux
// table's seed and the Retry-token key from crypto.Random. A draw that
// fails leaves its buffer as it was, all zeros, and a zero static key makes
// every stateless-reset token forgeable, so Listen must fail instead.
//
// What: LrIo, an Io whose random entry fails one chosen draw, and a test
// that Listen fails with Canceled when any one of its three draws fails and
// binds when none does.
//
// How: the native table with only the random entry replaced, so the UDP
// socket is a real one on 127.0.0.1; the entry counts its draws in a global
// and answers Other for the chosen one only, so a later draw that succeeds
// cannot hide an earlier failure.

import std.core
import std.crypto
import std.encoding
import std.raw
import std.task
import std.tls
import std.x509

struct LrWords {
    draws: raw.Atomic[i64]
    bad: raw.Atomic[i64]
}

var Lr: LrWords = LrWords(draws: raw.Atomic[i64].New(0), bad: raw.Atomic[i64].New(-1))

// LrNative is an Io over the native table, for the draws that succeed.
LrNative(): Io {
    return core.MakeIo(raw.Of(&task.NativeTable), 0)
}

// LrRandom draws from the system, except that draw number Lr.bad (from 0)
// answers Other.
LrRandom(io: Io, buf: mut []u8): core.IoResult {
    if Lr.draws.Add(1) == Lr.bad.Load() {
        return core.IoResult(value: 0, err: core.SysErr.Other, os: 0)
    }
    LrNative().Random(mut buf[..]) else {
        return core.IoResult(value: 0, err: core.SysErr.Other, os: 0)
    }
    return core.IoResult(value: 0, err: core.SysErr.None, os: 0)
}

const LrTable = core.IoTable(open: task.NativeTable.open, read: task.NativeTable.read, write: task.NativeTable.write,
    size: task.NativeTable.size, sync: task.NativeTable.sync, close: task.NativeTable.close,
    rename: task.NativeTable.rename, remove: task.NativeTable.remove, listen: task.NativeTable.listen,
    accept: task.NativeTable.accept, dial: task.NativeTable.dial, recv: task.NativeTable.recv,
    send: task.NativeTable.send, now: task.NativeTable.now, sleep: task.NativeTable.sleep,
    random: LrRandom, yield: task.NativeTable.yield, signal: task.NativeTable.signal,
    wait: task.NativeTable.wait, wake: task.NativeTable.wake, mkdir: task.NativeTable.mkdir,
    stat: task.NativeTable.stat, opendir: task.NativeTable.opendir, readdir: task.NativeTable.readdir,
    udp: task.NativeTable.udp, sendto: task.NativeTable.sendto, recvfrom: task.NativeTable.recvfrom,
    resolve: task.NativeTable.resolve, spawn: task.NativeTable.spawn, procwait: task.NativeTable.procwait,
    prockill: task.NativeTable.prockill, inherited: task.NativeTable.inherited,
    enter: core.InertHook, leave: core.InertHook, deadline: task.NativeTable.deadline,
    stdio: task.NativeTable.stdio, call: task.NativeTable.call)

// LrIo is an Io over LrTable whose draw number bad fails (none when bad is
// -1); it holds no loan (the table is a const, the static pseudo-loan).
LrIo(bad: i64): Io {
    Lr.draws.Store(0)
    Lr.bad.Store(bad)
    return core.MakeIo(raw.Of(&LrTable), 0)
}

test "Endpoint.Listen fails with Canceled when a random draw fails" (sys: &System) {
    a := sys.arena
    h := sys.heap
    certs := (try x509.ParsePem(a, QtLeafPem)).Done()
    blocks := try encoding.ParsePem(a, QtKeyPem)
    key := try crypto.ParsePrivateKey(blocks[0].der)
    ids: [1]tls.Identity = [tls.Identity(chain: certs[..], key: &key)]
    var tls_srv := tls.DefaultConfig
    tls_srv.identities = &ids
    var scfg := DefaultConfig
    scfg.tls = some(&tls_srv)

    // Draw 0 is the static key, 1 the demux seed, 2 the Retry-token key.
    for k in 0..3 {
        io := LrIo(i64(k))
        ep := Endpoint.Listen(h, io, &scfg, "127.0.0.1:0", "h3") else e {
            r := match e {
                Canceled { 1 }
                _ { 2 }
            }
            Assert(r == 1)
            continue
        }
        ep.EpAbandon()
        Assert(false)
    }

    // With every draw answered, Listen binds.
    io := LrIo(-1)
    ep := try Endpoint.Listen(h, io, &scfg, "127.0.0.1:0", "h3")
    Assert(ep.EpPort() > 0)
    Assert(Lr.draws.Load() == 3)
    ep.EpAbandon()
}
