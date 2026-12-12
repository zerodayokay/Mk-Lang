// Why: a replay should be testable against the intended trust anchor,
// service name and wall time even after the real certificate rotates.
// What: offline chain checks without a machine-wide trust store.
// How: normalize a DNS name with strict IDNA, parse bracketed IPv6
// separately and keep the trust file independent of the presented chain.

import std.net
import std.time
import std.url
import std.x509

error BadIdentity

Host(a: &Arena, input: str): BadIdentity!str from a {
    if input.Len() == 0 || input.Len() > 1024 {
        fail BadIdentity
    }
    if input.StartsWith("[") && input.EndsWith("]") {
        endpoint := a.Fmt("{input}:443", (input)) else { fail BadIdentity }
        addr := net.ParseAddr(endpoint) else { fail BadIdentity }
        if !addr.v6 {
            fail BadIdentity
        }
        return a.Dup(input) else { fail BadIdentity }
    }
    result := url.DomainToAscii(a, input, true) else { fail BadIdentity }
    if result == "" {
        fail BadIdentity
    }
    return result
}

Verify(sys: &System, rootfile: str, chainfile: str, host: str, epoch: str): int {
    a := sys.arena
    name := Host(a, host) else {
        return Refuse(sys, "invalid host")
    }
    seconds := epoch.ParseInt() else {
        return Refuse(sys, "invalid epoch")
    }
    if seconds < 0 || seconds > 253402300799 {
        return Refuse(sys, "epoch outside supported range")
    }
    ca := Load(a, sys.io, rootfile) else {
        return Refuse(sys, "cannot read trust anchors")
    }
    pem := Load(a, sys.io, chainfile) else {
        return Refuse(sys, "cannot read peer chain")
    }
    roots := x509.ParsePem(a, ca) else {
        return Refuse(sys, "invalid trust anchors")
    }
    presented := x509.ParsePem(a, pem) else {
        return Refuse(sys, "invalid peer chain")
    }
    count := presented.Items().Len()
    trusted := roots.Items().Len()
    if count == 0 || trusted == 0 {
        return Refuse(sys, "missing certificates")
    }
    pool := x509.Pool.New(roots.Items())
    when := time.FromUnix(seconds, 0)
    x509.Verify(a, sys.io, presented.Items(), &pool, when, name) else {
        return Refuse(sys, "certificate verification failed")
    }
    // Exercise public key extraction after verifying the chain. Verification
    // of the issuer signature alone does not consume the leaf key.
    leaf := presented.Items()[0]
    _ = leaf.PublicKey() else {
        return Refuse(sys, "unsupported peer key")
    }
    sys.Print("verified chain={count} roots={trusted}\n", (count, trusted)) else { return 1 }
    return 0
}
