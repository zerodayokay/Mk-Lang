// Why: on macOS the system's trusted roots are the Keychain's: Apple's
// roots, with the trust an administrator or a user gives or denies a
// certificate, which no bundle file records.
//
// What: KcAdd, the Keychain's trusted roots added to a list, with its
// parts KcLoad (the records, read on a blocking-pool thread), KcTrusted
// (the verdict per certificate) and KcRecords.
//
// How: std.sys's KeychainRoots writes each certificate of the user, admin
// and system trust-settings domains with that domain's verdict for TLS
// servers; KcTrusted then decides as Go's crypto/x509 did on macOS
// (root_darwin.go before 1.18). Details follow.

// The rule, for each certificate (by its DER): its verdict is the user
// domain's when the user domain lists it with settings that could be read,
// else the admin domain's, else none. It is trusted when that verdict is
// not Deny, and it is self-issued (subject equal to issuer) and in the
// system domain or listed by the user or admin domain with the verdict
// TrustRoot, or it is not self-issued, listed so, with TrustAsRoot. So a user's or administrator's Deny removes one of Apple's
// roots, TrustRoot adds a root of one's own, and a setting limited to
// another policy or to one host decides nothing. The records are read
// into a sub-arena, and only a trusted certificate's DER is copied into
// the caller's arena.

import std.core
import std.runtime
import std.sys

// KcRoom is the records' first buffer; Apple's roots take about 200 KiB.
const KcRoom: int = 262_144

// KcTries bounds the asks when the store grows between one and the next.
const KcTries: int = 4

// KcHead is a record's header: the domain, the verdict, and the DER's
// length in 4 bytes, little-endian (std/sys/macos/keychain.mk).
const KcHead: int = 6

// The record's domains and verdicts, as std/sys/macos/keychain.mk writes
// them.
const KcUser: u8 = 0
const KcAdmin: u8 = 1
const KcSystem: u8 = 2
const KcTrustRoot: u8 = 1
const KcTrustAsRoot: u8 = 2
const KcDeny: u8 = 3
const KcUnread: u8 = 5

// KcRec is one record: its domain, its verdict, and its DER's span in the
// records.
struct KcRec {
    domain: u8
    verdict: u8
    at: int
    end: int
}

// KcJob is one KeychainRoots call, moved to a pool thread and back.
struct KcJob {
    out: mut []u8
    value: i64
    err: core.SysErr
}

// KcRun is KeychainRoots, run by runtime.Blocking off the task's stack.
KcRun(j: KcJob): KcJob {
    KcJob(out, ..) := j
    r := sys.KeychainRoots(out)
    return KcJob(out, value: r.value, err: r.err)
}

// KcAdd adds the Keychain's trusted roots to out and is whether the
// Keychain could be read; when it could not (another target, a simulated
// Io, a framework or an entry missing, the system domain unreadable)
// nothing is added. Fails with Canceled (before the read starts) and
// OutOfMemory. O(records x user and admin records); allocates the
// trusted certificates' DER in a, the records in a sub-arena freed after.
KcAdd(a: &Arena into out, io: Io, out: mut List[Certificate]): Canceled|OutOfMemory!bool {
    if Target.os != core.Os.Macos || Simulated(io) {
        return false
    }
    var scratch := try a.Sub()
    defer scratch.Free()
    got := try KcLoad(&scratch, io)
    recs := got else return false
    try KcTrusted(a, &scratch, recs, out)
    return true
}

// KcLoad is the records of KeychainRoots in a, or none when the Keychain
// cannot be read or the records pass MaxBundle. The ask runs on a
// blocking-pool thread, whose stack the frameworks need, and is asked
// again with the room the last answer named, up to KcTries times.
KcLoad(a: &Arena, io: Io): Canceled|OutOfMemory!?[]u8 from a {
    var room := KcRoom
    for _ in 0..KcTries {
        var buf := try a.Slice[u8](room)
        j := try runtime.Blocking(
            io,
            KcJob(out: mut buf[..], value: 0, err: core.SysErr.None),
            KcRun,
        )
        if j.err != core.SysErr.None || j.value < 0 || j.value > MaxBundle {
            return none
        }
        if j.value <= i64(room) {
            return some(buf[0..int(j.value)])
        }
        room = int(j.value) + KcRoom / 4
    }
    return none
}

// KcRecords is recs' records, up to the first that runs past the end or
// names an empty DER (std.sys writes none such). O(records); allocates
// the list in a.
KcRecords(a: &Arena, recs: []u8): OutOfMemory!List[KcRec] from a {
    var list := List[KcRec].New(a)
    var at := 0
    for recs.Len() - at >= KcHead {
        n := int(recs[at + 2]) | (int(recs[at + 3]) << 8) | (int(recs[at + 4]) << 16) | (int(recs[at + 5]) << 24)
        if n <= 0 || n > recs.Len() - at - KcHead {
            break
        }
        try list.Push(KcRec(
            domain: recs[at],
            verdict: recs[at + 1],
            at: at + KcHead,
            end: at + KcHead + n,
        ))
        at += KcHead + n
    }
    return list
}

// KcTrusted adds to out each certificate of recs the rule (above) trusts,
// once per record that lists it; a DER that does not parse is skipped.
// The DER is copied into a; scratch holds the record list. O(records x
// user and admin records) DER comparisons.
KcTrusted(
    a: &Arena into out,
    scratch: &Arena,
    recs: []u8,
    out: mut List[Certificate],
): OutOfMemory!void {
    list := try KcRecords(scratch, recs)
    rs := list.Done()
    for i in 0..rs.Len() {
        r := rs[i]
        der := recs[r.at..r.end]
        v := KcVerdictOf(recs, rs[..], der)
        if v == KcDeny {
            continue
        }
        if r.domain != KcSystem && v != KcTrustRoot && v != KcTrustAsRoot {
            continue
        }
        c := ParseDer(der) else continue
        root := Same(c.IssuerDer(), c.SubjectDer())
        ok := if r.domain == KcSystem { root } else { (v == KcTrustRoot && root) || (v == KcTrustAsRoot && !root) }
        if !ok {
            continue
        }
        copy := try a.Slice[u8](der.Len())
        copy.CopyFrom(der)
        try out.Push(Moved(&c, copy[..]))
    }
}

// KcVerdictOf is der's verdict: the user domain's record's when there is
// one with settings that could be read, else the admin domain's, else 0.
KcVerdictOf(recs: []u8, rs: []KcRec, der: []u8): u8 {
    var admin: u8 = 0
    var has_admin := false
    for r in rs {
        if r.domain == KcSystem || r.verdict == KcUnread || !Same(recs[r.at..r.end], der) {
            continue
        }
        if r.domain == KcUser {
            return r.verdict
        }
        if r.domain == KcAdmin && !has_admin {
            admin = r.verdict
            has_admin = true
        }
    }
    return admin
}
