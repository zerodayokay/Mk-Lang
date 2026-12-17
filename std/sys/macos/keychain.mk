// Why: macOS keeps its trusted roots, and the trust an administrator or a
// user gives or denies a certificate, in the Keychain's trust settings,
// which only Security.framework reads; the link knows libSystem alone.
//
// What: KeychainRoots, the certificates of the three trust-settings
// domains with each one's verdict for TLS servers.
//
// How: Security.framework and CoreFoundation.framework are loaded at run
// time by absolute path (DlOpen) and each entry is found with dlsym, so a
// program that never asks loads nothing new. The entries are called through
// fn values made from those addresses, with their C signatures (Apple's
// SecTrustSettings.h, SecCertificate.h, SecPolicy.h and CoreFoundation's
// headers), on the calling thread's stack: std.x509 calls this on a
// blocking-pool thread (runtime.Blocking), never on a task's stack. The
// verdict follows Go's crypto/x509 (root_darwin.go before 1.18). More below.

// The domains are read user, admin, then system, each with
// SecTrustSettingsCopyCertificates; a domain with no trust settings
// (errSecNoTrustSettings) adds nothing. A certificate of the user or admin
// domain gets that domain's verdict from SecTrustSettingsCopyTrustSettings:
// an empty settings array is TrustRoot; else the first dictionary that is
// not limited to a policy other than SSL (SecPolicyCopyProperties's
// SecPolicyOid) and not limited to a host (kSecTrustSettingsPolicyString)
// decides: no kSecTrustSettingsResult is TrustRoot, and TrustRoot,
// TrustAsRoot and Deny are taken as they are, and anything else is no
// verdict; settings that cannot be read are marked so (KcUnread), since Go
// then reads the admin domain's. The system domain's certificates
// are Apple's roots and are not asked. Every object copied or created here
// is released before return; nothing CoreFoundation owns is kept.

import std.core
import std.raw

// The frameworks' images. Both live in the dyld shared cache, which dlopen
// reads; no file need exist at the path.
const KcSecurity: str = "/System/Library/Frameworks/Security.framework/Security"
const KcFoundation: str = "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation"

// SecTrustSettingsDomain: kSecTrustSettingsDomainUser, Admin, System.
const KcUser: u32 = 0
const KcAdmin: u32 = 1
const KcSystem: u32 = 2

// errSecNoTrustSettings: the domain holds no trust settings.
const KcNoSettings: i32 = -25263

// The record's verdict byte: KcAsked for a system root, which is not
// asked; SecTrustSettingsResult's TrustRoot, TrustAsRoot and Deny;
// KcNoVerdict for settings that give none for TLS; KcUnread for settings
// that cannot be read.
const KcAsked: u8 = 0
const KcTrustRoot: u8 = 1
const KcTrustAsRoot: u8 = 2
const KcDeny: u8 = 3
const KcNoVerdict: u8 = 4
const KcUnread: u8 = 5

// KcHead is a record's header: the domain, the verdict, and the DER's
// length in 4 bytes, little-endian.
const KcHead: int = 6

// kCFStringEncodingUTF8 and kCFNumberSInt32Type.
const KcUtf8: u32 = 0x0800_0100
const KcSInt32: int = 3

// KcEntries is each entry's address, called with the C signature its
// helper below names.
struct KcEntries {
    copy_certs: uint
    copy_settings: uint
    cert_data: uint
    policy_props: uint
    count: uint
    at: uint
    data_len: uint
    data_ptr: uint
    dict_get: uint
    num_get: uint
    str_make: uint
    equal: uint
    release: uint
}

// KcKeys are the CFStrings the verdict reads, each created here and
// released by KcFreeKeys: kSecTrustSettingsPolicy,
// kSecTrustSettingsPolicyString, kSecTrustSettingsResult, kSecPolicyOid
// and kSecPolicyAppleSSL's OID (Apple defines each as this string).
struct KcKeys {
    policy: uint
    policy_string: uint
    result: uint
    oid: uint
    ssl: uint
}

/// KeychainRoots writes the certificates of macOS's trust-settings
/// domains into out as records: the domain (0 user, 1 admin, 2 system),
/// the verdict for TLS servers (0 for a system root, which is not asked;
/// 1 TrustRoot, 2 TrustAsRoot, 3 Deny; 4 none; 5 settings that cannot be
/// read), the DER's length (4 bytes, little-endian) and the DER, the user
/// domain's first, then the admin's, then the system's. value is how many
/// bytes all the records take; out holds the records that fit, in order,
/// and nothing past them, so when value passes out.Len() the caller asks
/// again with more room. A user or admin domain that
/// cannot be read, and a certificate whose DER cannot be copied, is
/// skipped. Unsupported when either framework or one of its entries cannot
/// be loaded, and on every other target; Other, with the OSStatus in os,
/// when the system domain cannot be read, or a key cannot be made (os 0).
/// Blocking (the Keychain's daemon answers); call it off a task's stack.
/// O(certificates x settings) framework calls; allocates nothing of its
/// own.
export KeychainRoots(out: mut []u8): OsResult {
    sec := DlOpen(KcSecurity, 2)
    if sec.err != core.SysErr.None {
        return NotBuilt()
    }
    cf := DlOpen(KcFoundation, 2)
    if cf.err != core.SysErr.None {
        DlClose(Trunc[uint](sec.value))
        return NotBuilt()
    }
    r := KcRead(Trunc[uint](sec.value), Trunc[uint](cf.value), out)
    DlClose(Trunc[uint](cf.value))
    DlClose(Trunc[uint](sec.value))
    return r
}

// KcRead is KeychainRoots with both frameworks open.
KcRead(sec: uint, cf: uint, out: mut []u8): OsResult {
    e := KcFind(sec, cf) else return NotBuilt()
    k := KcMakeKeys(&e) else return OsResult(value: 0, err: core.SysErr.Other, os: 0)
    var at := 0
    for domain in [KcUser, KcAdmin, KcSystem] {
        (st, arr) := KcCopyCerts(&e, domain)
        if st == KcNoSettings {
            continue
        }
        if st != 0 || arr == 0 {
            if domain == KcSystem {
                KcFreeKeys(&e, &k)
                return OsResult(value: 0, err: core.SysErr.Other, os: i64(st))
            }
            continue
        }
        n := KcCount(&e, arr)
        for i in 0..n {
            cert := KcAt(&e, arr, i)
            if cert == 0 {
                continue
            }
            verdict := if domain == KcSystem { KcAsked } else { KcVerdict(&e, &k, cert, domain) }
            at = KcPut(&e, cert, Trunc[u8](domain), verdict, out, at)
        }
        KcRelease(&e, arr)
    }
    KcFreeKeys(&e, &k)
    return OsResult(value: i64(at), err: core.SysErr.None, os: 0)
}

// KcPut appends cert's record at at when it fits in out and is the offset
// after it, fitting or not; a certificate whose DER cannot be copied adds
// nothing.
KcPut(e: &KcEntries, cert: uint, domain: u8, verdict: u8, out: mut []u8, at: int): int {
    data := KcCertData(e, cert)
    if data == 0 {
        return at
    }
    der := KcBytes(e, data)
    n := der.Len()
    if n > 0 && n <= 0x7FFF_FFFF {
        if at + KcHead + n <= out.Len() {
            out[at] = domain
            out[at + 1] = verdict
            out[at + 2] = Trunc[u8](n)
            out[at + 3] = Trunc[u8](n >> 8)
            out[at + 4] = Trunc[u8](n >> 16)
            out[at + 5] = Trunc[u8](n >> 24)
            (mut out[at + KcHead..at + KcHead + n]).CopyFrom(der)
        }
        KcRelease(e, data)
        return at + KcHead + n
    }
    KcRelease(e, data)
    return at
}

// KcVerdict is cert's verdict for TLS servers in domain's trust settings.
KcVerdict(e: &KcEntries, k: &KcKeys, cert: uint, domain: u32): u8 {
    (st, arr) := KcCopySettings(e, cert, domain)
    if st != 0 || arr == 0 {
        return KcUnread
    }
    n := KcCount(e, arr)
    var verdict := KcNoVerdict
    if n == 0 {
        // "An empty trust settings array means always trust this
        // certificate", as TrustRoot.
        verdict = KcTrustRoot
    }
    for i in 0..n {
        d := KcAt(e, arr, i)
        if d == 0 || !KcForSsl(e, k, d) || KcGet(e, d, k.policy_string) != 0 {
            continue
        }
        r := KcGet(e, d, k.result)
        if r == 0 {
            verdict = KcTrustRoot
            break
        }
        v := KcNumber(e, r) else continue
        if v == i32(KcTrustRoot) || v == i32(KcTrustAsRoot) || v == i32(KcDeny) {
            verdict = Trunc[u8](v)
            break
        }
    }
    KcRelease(e, arr)
    return verdict
}

// KcForSsl is whether the settings dictionary d applies to SSL: it names
// no policy, or its policy's OID is Apple's SSL policy.
KcForSsl(e: &KcEntries, k: &KcKeys, d: uint): bool {
    pol := KcGet(e, d, k.policy)
    if pol == 0 {
        return true
    }
    props := KcPolicyProps(e, pol)
    if props == 0 {
        return false
    }
    oid := KcGet(e, props, k.oid)
    ssl := oid != 0 && KcEqual(e, oid, k.ssl)
    KcRelease(e, props)
    return ssl
}

// KcFind is every entry's address, or none when one is missing.
KcFind(sec: uint, cf: uint): ?KcEntries {
    e := KcEntries(copy_certs: KcSym(sec, "SecTrustSettingsCopyCertificates"),
        copy_settings: KcSym(
            sec,
            "SecTrustSettingsCopyTrustSettings",
        ), cert_data: KcSym(sec, "SecCertificateCopyData"),
        policy_props: KcSym(sec, "SecPolicyCopyProperties"), count: KcSym(cf, "CFArrayGetCount"),
        at: KcSym(
            cf,
            "CFArrayGetValueAtIndex",
        ), data_len: KcSym(cf, "CFDataGetLength"), data_ptr: KcSym(cf, "CFDataGetBytePtr"),
        dict_get: KcSym(cf, "CFDictionaryGetValue"), num_get: KcSym(cf, "CFNumberGetValue"),
        str_make: KcSym(
            cf,
            "CFStringCreateWithBytes",
        ), equal: KcSym(cf, "CFEqual"), release: KcSym(cf, "CFRelease"))
    for x in [e.copy_certs, e.copy_settings, e.cert_data, e.policy_props, e.count, e.at, e.data_len, e.data_ptr, e.dict_get,
        e.num_get, e.str_make, e.equal, e.release] {
        if x == 0 {
            return none
        }
    }
    return some(e)
}

// KcSym is the address of name in the library h, 0 when it has none.
KcSym(h: uint, name: str): uint {
    p := DlSymbol(h, name) else return 0
    return raw.Addr(p)
}

// KcMakeKeys creates the keys, or none (with none left) when one cannot
// be made.
KcMakeKeys(e: &KcEntries): ?KcKeys {
    var k := KcKeys(policy: KcString(e, "kSecTrustSettingsPolicy"), policy_string: KcString(
        e,
        "kSecTrustSettingsPolicyString",
    ),
        result: KcString(
            e,
            "kSecTrustSettingsResult",
        ), oid: KcString(e, "SecPolicyOid"), ssl: KcString(e, "1.2.840.113635.100.1.3"))
    if k.policy == 0 || k.policy_string == 0 || k.result == 0 || k.oid == 0 || k.ssl == 0 {
        KcFreeKeys(e, &k)
        return none
    }
    return some(k)
}

// KcFreeKeys releases every key k holds.
KcFreeKeys(e: &KcEntries, k: &KcKeys) {
    for s in [k.policy, k.policy_string, k.result, k.oid, k.ssl] {
        if s != 0 {
            KcRelease(e, s)
        }
    }
}

// The helpers below each call one entry with its C signature; a
// CoreFoundation object is a uint (a CFTypeRef), a Boolean a u8, a CFIndex
// an int.

// KcCopyCerts is SecTrustSettingsCopyCertificates(domain, &arr): its
// OSStatus and the array it copied (0 none).
KcCopyCerts(e: &KcEntries, domain: u32): (st: i32, arr: uint) {
    var arr: uint = 0
    var st: i32 = 0
    unsafe "copy_certs is dlsym's SecTrustSettingsCopyCertificates: OSStatus (SecTrustSettingsDomain, CFArrayRef *); arr is a live local the call writes" {
        f := raw.FnFromAddr[fn(u32, *uint): i32](e.copy_certs)
        st = f(domain, raw.OfMut(mut arr))
    }
    return (st, arr)
}

// KcCopySettings is SecTrustSettingsCopyTrustSettings(cert, domain,
// &arr): its OSStatus and the array it copied (0 none).
KcCopySettings(e: &KcEntries, cert: uint, domain: u32): (st: i32, arr: uint) {
    var arr: uint = 0
    var st: i32 = 0
    unsafe "copy_settings is dlsym's SecTrustSettingsCopyTrustSettings: OSStatus (SecCertificateRef, SecTrustSettingsDomain, CFArrayRef *); cert is an element of a live array; arr is a live local the call writes" {
        f := raw.FnFromAddr[fn(uint, u32, *uint): i32](e.copy_settings)
        st = f(cert, domain, raw.OfMut(mut arr))
    }
    return (st, arr)
}

// KcCertData is SecCertificateCopyData(cert), 0 when it fails.
KcCertData(e: &KcEntries, cert: uint): uint {
    unsafe "cert_data is dlsym's SecCertificateCopyData: CFDataRef (SecCertificateRef); cert is an element of a live array" {
        f := raw.FnFromAddr[fn(uint): uint](e.cert_data)
        return f(cert)
    }
}

// KcPolicyProps is SecPolicyCopyProperties(pol), 0 when it fails.
KcPolicyProps(e: &KcEntries, pol: uint): uint {
    unsafe "policy_props is dlsym's SecPolicyCopyProperties: CFDictionaryRef (SecPolicyRef); pol is a value of a live settings dictionary" {
        f := raw.FnFromAddr[fn(uint): uint](e.policy_props)
        return f(pol)
    }
}

// KcCount is CFArrayGetCount(arr), 0 when it is negative.
KcCount(e: &KcEntries, arr: uint): int {
    unsafe "count is dlsym's CFArrayGetCount: CFIndex (CFArrayRef); arr is a live array" {
        f := raw.FnFromAddr[fn(uint): int](e.count)
        n := f(arr)
        return if n < 0 { 0 } else { n }
    }
}

// KcAt is CFArrayGetValueAtIndex(arr, i), for i below KcCount(arr).
KcAt(e: &KcEntries, arr: uint, i: int): uint {
    unsafe "at is dlsym's CFArrayGetValueAtIndex: const void *(CFArrayRef, CFIndex); arr is a live array and i is below its count" {
        f := raw.FnFromAddr[fn(uint, int): uint](e.at)
        return f(arr, i)
    }
}

// KcBytes is the bytes of the live CFData data, valid until it is
// released.
KcBytes(e: &KcEntries, data: uint): []u8 {
    unsafe "data_len and data_ptr are dlsym's CFDataGetLength: CFIndex (CFDataRef) and CFDataGetBytePtr: const UInt8 *(CFDataRef); data is live, and the caller copies the bytes before releasing it" {
        len := raw.FnFromAddr[fn(uint): int](e.data_len)
        ptr := raw.FnFromAddr[fn(uint): *u8](e.data_ptr)
        n := len(data)
        p := ptr(data)
        if n <= 0 || raw.IsNull(p) {
            return raw.Slice(p, 0)
        }
        return raw.Slice(p, n)
    }
}

// KcGet is CFDictionaryGetValue(d, key), 0 when key is absent.
KcGet(e: &KcEntries, d: uint, key: uint): uint {
    unsafe "dict_get is dlsym's CFDictionaryGetValue: const void *(CFDictionaryRef, const void *); d is a live dictionary and key a live CFString" {
        f := raw.FnFromAddr[fn(uint, uint): uint](e.dict_get)
        return f(d, key)
    }
}

// KcNumber is the CFNumber num as an SInt32, or none when it does not fit.
KcNumber(e: &KcEntries, num: uint): ?i32 {
    var v: i32 = 0
    unsafe "num_get is dlsym's CFNumberGetValue: Boolean (CFNumberRef, CFNumberType, void *); num is a live value of a settings dictionary and v a live local of the SInt32 the type names" {
        f := raw.FnFromAddr[fn(uint, int, *i32): u8](e.num_get)
        if f(num, KcSInt32, raw.OfMut(mut v)) == 0 {
            return none
        }
    }
    return some(v)
}

// KcString is a new CFString of s (UTF-8), 0 when it cannot be made.
KcString(e: &KcEntries, s: str): uint {
    unsafe "str_make is dlsym's CFStringCreateWithBytes: CFStringRef (CFAllocatorRef, const UInt8 *, CFIndex, CFStringEncoding, Boolean); s's bytes are live across the call, which copies them" {
        f := raw.FnFromAddr[fn(uint, *u8, int, u32, u8): uint](e.str_make)
        return f(0, raw.StrData(s), s.Len(), KcUtf8, 0)
    }
}

// KcEqual is CFEqual(a, b).
KcEqual(e: &KcEntries, a: uint, b: uint): bool {
    unsafe "equal is dlsym's CFEqual: Boolean (CFTypeRef, CFTypeRef); a and b are live objects" {
        f := raw.FnFromAddr[fn(uint, uint): u8](e.equal)
        return f(a, b) != 0
    }
}

// KcRelease is CFRelease(x), for an object this file copied or created.
KcRelease(e: &KcEntries, x: uint) {
    unsafe "release is dlsym's CFRelease: void (CFTypeRef); x is an object this file owns, released once" {
        f := raw.FnFromAddr[fn(uint)](e.release)
        f(x)
    }
}
