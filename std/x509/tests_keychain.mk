// Why: on macOS SystemRoots reads the Keychain's trust settings; each rule
// of the verdict needs a test that runs on every target, and the real read
// needs one that runs on a Mac.
// What: KcTrusted against a table of records made of a root and a leaf;
// KcRecords on cut and lying records; KcAdd and SystemRoots under a Sim; on
// macOS, KeychainRoots, KcLoad and SystemRoots against the real Keychain.
// How: a case is a string, one record per word: the domain (U user, A
// admin, S system), the verdict digit, the certificate (r the root, l the
// leaf, x bytes that do not parse), then '|' and the trusted ones in order.

import std.core
import std.fs
import std.raw
import std.runtime
import std.sim

// KtCases are the verdict's rules, each a case as the header says.
const KtCases: [24]str = [
    // A system root is trusted; a system certificate that is not
    // self-issued is not.
    "S0r|r",
    "S0l|",
    // A user's or an administrator's Deny removes a system root.
    "S0r U3r|",
    "S0r A3r|",
    // The user's settings decide over the administrator's, whatever the
    // records' order, even when they give no verdict.
    "U1r A3r S0r|r",
    "A3r U1r S0r|r",
    "U4r A3r S0r|r",
    "A2l U3l|",
    // Settings the user domain could not read leave the decision to the
    // administrator's, and unreadable admin settings decide nothing.
    "U5r A3r S0r|",
    "S0r A5r|r",
    "U5l A2l|l",
    // TrustRoot adds a self-issued certificate of one's own, never one
    // that is not; TrustAsRoot the reverse.
    "U1r|r",
    "A1r|r",
    "U1l|",
    "U2l|l",
    "A2l|l",
    "U2r|",
    // A system root stays trusted when the user's TrustAsRoot names it, as
    // Go keeps the system domain's roots unless denied.
    "U2r S0r|r",
    // No verdict (a setting for another policy or one host) adds nothing.
    "A4r|",
    "U4l|",
    // Each certificate once, first seen first; bytes that do not parse
    // are skipped.
    "S0r S0r U1r|r",
    "U1r S0l U2l|rl",
    "S0x|",
    "S0x S0r|r",
]

// KtDer is the DER the case letter c names: SpChain's root (r), its leaf
// (l), or bytes that do not parse (x).
KtDer(a: &Arena, c: u8): []u8 from a {
    certs := ParsePem(a, SpChain).Must().Done()
    if c == b'r' {
        return certs[1].data
    }
    if c == b'l' {
        return certs[0].data
    }
    return b"\x30\x03\x02\x01\x00"
}

// KtRecords is the records of the case's words, as std.sys writes them.
KtRecords(a: &Arena, words: str): []u8 from a {
    var out := List[u8].New(a)
    for w in words.Split(" ") {
        if w.Len() != 3 {
            continue
        }
        domain := match w.Byte(0) {
            b'U' { KcUser }
            b'A' { KcAdmin }
            _ { KcSystem }
        }
        der := KtDer(a, w.Byte(2))
        n := der.Len()
        out.Push(domain).Must()
        out.Push(w.Byte(1) - b'0').Must()
        out.Push(Trunc[u8](n)).Must()
        out.Push(Trunc[u8](n >> 8)).Must()
        out.Push(Trunc[u8](n >> 16)).Must()
        out.Push(Trunc[u8](n >> 24)).Must()
        for b in der {
            out.Push(b).Must()
        }
    }
    return out.Done()[..]
}

// KtTrusted is the pool KcTrusted and Unique make of recs, as SystemRoots
// makes it.
KtTrusted(a: &Arena, recs: []u8): []Certificate from a {
    var out := List[Certificate].New(a)
    {
        var scratch := a.Sub().Must()
        defer scratch.Free()
        KcTrusted(a, &scratch, recs, mut out).Must()
    }
    all := out.Done()
    k := Unique(a, all).Must()
    return all[0..k]
}

// KtNames is the case letters of pool's certificates, in order.
KtNames(a: &Arena, pool: []Certificate): str from a {
    var s := ""
    for c in pool {
        s = if Same(
            c.data,
            KtDer(a, b'r'),
        ) { a.Fmt("{s}r", (s)).Must() } else { a.Fmt("{s}l", (s)).Must() }
    }
    return s
}

// KtHas is whether pool holds a certificate whose DER is der.
KtHas(pool: []Certificate, der: []u8): bool {
    for c in pool {
        if Same(c.data, der) {
            return true
        }
    }
    return false
}

test "Keychain-Verdict each rule of the trust settings, by table" (sys: &System) {
    a := sys.arena
    var bad := 0
    for c in KtCases {
        var bar := 0
        for c.Byte(bar) != b'|' {
            bar += 1
        }
        got := KtNames(a, KtTrusted(a, KtRecords(a, c[0..bar])))
        if got != c[bar + 1..] {
            sys.Print("case {c}: got {got}\n", (c, got)) else {}
            bad += 1
        }
    }
    Assert(bad == 0)
}

test "Keychain-Verdict a trusted certificate's DER is the caller's copy, not the records'" (sys: &System) {
    a := sys.arena
    recs := KtRecords(a, "S0r U2l")
    pool := KtTrusted(a, recs)
    Assert(pool.Len() == 2)
    lo := raw.Addr(raw.Data(recs))
    hi := lo + Trunc[uint](recs.Len())
    for c in pool {
        at := raw.Addr(raw.Data(c.data))
        Assert(at < lo || at >= hi)
    }
    // The parts read as the original's.
    want := ParsePem(a, SpChain).Must()
    Assert(pool[0].Subject(a).Must() == want[1].Subject(a).Must())
    Assert(pool[1].Subject(a).Must() == want[0].Subject(a).Must())
}

test "Keychain-Records a cut or lying record ends the list; the records before it stay" (sys: &System) {
    a := sys.arena
    one := KtRecords(a, "S0r")
    Assert(KcRecords(a, one).Must().Len() == 1)
    // A header cut short.
    var cut := List[u8].New(a)
    for b in one {
        cut.Push(b).Must()
    }
    for b in [2, 0, 9] {
        cut.Push(Trunc[u8](b)).Must()
    }
    Assert(KcRecords(a, cut.Done()[..]).Must().Len() == 1)
    // A length past the end, and an empty DER.
    Assert(KcRecords(a, b"\x02\x00\xE8\x03\x00\x00\x30\x00").Must().Len() == 0)
    Assert(KcRecords(a, b"\x02\x00\x00\x00\x00\x00").Must().Len() == 0)
    Assert(KcRecords(a, b"").Must().Len() == 0)
    // A length with the top bit set is not negative room.
    Assert(KcRecords(a, b"\x02\x00\x01\x00\x00\x80\x30").Must().Len() == 0)
}

test "Keychain-Sim a simulated Io never reaches the Keychain; SystemRoots reads the Sim's own disk" (sys: &System) {
    a := sys.arena
    var s := sim.Sim.New(a, 1).Must()
    io := s.Io()
    var out := List[Certificate].New(a)
    Assert(!KcAdd(a, io, mut out).Must() && out.Len() == 0)
    Assert(!KcAdd(a, io.NoCancel(), mut out).Must() && out.Len() == 0)
    // macOS's usual bundle, and Linux's last.
    fs.MakeDirAll(io, "/etc/ssl").Must()
    fs.WriteAll(io, "/etc/ssl/cert.pem", SpRoot.AsBytes()).Must()
    pool := SystemRoots(a, io).Must()
    if Target.os == core.Os.Windows {
        Assert(pool.system && pool.certs.Len() == 0)
    } else {
        want := ParsePem(a, SpRoot).Must()
        Assert(!pool.system && pool.certs.Len() == 1 && Same(pool.certs[0].data, want[0].data))
    }
    s.Free()
}

test "Keychain-Native KeychainRoots is Unsupported off macOS; on macOS it names its room and writes nothing that does not fit" (sys: &System) {
    var small: [8]u8 = [0xAA; 8]
    // On a blocking-pool thread, as KcLoad asks: the frameworks need its
    // stack.
    r := runtime.Blocking(
        sys.io,
        KcJob(out: mut small, value: 0, err: core.SysErr.None),
        KcRun,
    ).Must()
    if Target.os != core.Os.Macos {
        Assert(r.err == core.SysErr.Unsupported)
        var out := List[Certificate].New(sys.arena)
        Assert(!KcAdd(sys.arena, sys.io, mut out).Must() && out.Len() == 0)
        return
    }
    Assert(r.err == core.SysErr.None && r.value > 8)
    for b in small {
        Assert(b == 0xAA)
    }
}

test "Keychain-Native on macOS the records hold Apple's roots, and SystemRoots is their trusted set" (sys: &System) {
    if Target.os != core.Os.Macos {
        return
    }
    a := sys.arena
    got := KcLoad(a, sys.io).Must()
    recs := got else {
        Panic("the Keychain could not be read")
    }
    list := KcRecords(a, recs).Must()
    var system := 0
    var at := 0
    for r in list {
        // The records cover the buffer: none was cut.
        Assert(r.at == at + KcHead && r.domain <= KcSystem && r.verdict <= KcUnread)
        Assert(r.domain != KcSystem || r.verdict == 0)
        at = r.end
        if r.domain == KcSystem {
            system += 1
        }
    }
    Assert(at == recs.Len() && system > 0)
    trusted := KtTrusted(a, recs)
    Assert(trusted.Len() > 0)
    // Every trusted certificate is one of the records'.
    for c in trusted {
        var found := false
        for r in list {
            found = found || Same(recs[r.at..r.end], c.data)
        }
        Assert(found)
    }
    // With neither variable set, SystemRoots is that set; a second call
    // reads the same. Compared as sets: each read asks the Keychain again.
    if sys.Env("SSL_CERT_FILE").IsNone() && sys.Env("SSL_CERT_DIR").IsNone() {
        one := SystemRoots(a, sys.io).Must()
        two := SystemRoots(a, sys.io.NoCancel()).Must()
        Assert(one.certs.Len() == trusted.Len() && two.certs.Len() == trusted.Len())
        for c in trusted {
            Assert(KtHas(one.certs, c.data) && KtHas(two.certs, c.data))
        }
    }
}

test "Keychain-Env [env SSL_CERT_FILE=/mk-x509-no-such-file SSL_CERT_DIR=/mk-x509-no-such-dir] the variables name the roots, so the Keychain is not read" (sys: &System) {
    file := sys.Env("SSL_CERT_FILE") else return
    if file != "/mk-x509-no-such-file" {
        return
    }
    pool := SystemRoots(sys.arena, sys.io).Must()
    Assert(pool.certs.Len() == 0 && pool.system == (Target.os == core.Os.Windows))
}
