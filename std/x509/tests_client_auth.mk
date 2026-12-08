// Why: mutual TLS servers authenticate clients with x509.VerifyClient, which
// must require id-kp-clientAuth when EKU is present and reject serverAuth-only
// or untrusted chains without requiring a hostname match.
//
// What: test blocks for x509.VerifyClient against valid clientAuth chains,
// serverAuth-only EKU chains, and untrusted CAs, plus verifying x509.Verify
// rejects a clientAuth-only certificate.
//
// How: run by mk test --std std.x509 using deterministic long-lived test
// certificates (2000-2200) and a simulated wall clock at 2026-01-01.

import std.time

const CaClientRootPem: str = """
    -----BEGIN CERTIFICATE-----
    MIIBLjCB4aADAgECAgEKMAUGAytlcDAeMRwwGgYDVQQDExNUZXN0IENsaWVudCBS
    b290IENBMCAXDTAwMDEwMTAwMDAwMFoYDzIyMDAwMTAxMDAwMDAwWjAeMRwwGgYD
    VQQDExNUZXN0IENsaWVudCBSb290IENBMCowBQYDK2VwAyEAIats4l71lD57Lj+8
    iOK7m5srAJnraebUj1TJha06EAejQjBAMA4GA1UdDwEB/wQEAwIBBjAPBgNVHRMB
    Af8EBTADAQH/MB0GA1UdDgQWBBTpfNJFm/AIm8TXkbuExxxnJBSaVzAFBgMrZXAD
    QQAtg50KanxsjjYd5yp6CLudSAPfb+eqYhrKoqi++eXDYQ5si+x2OyMslpr4REmM
    t1V08Uoy75UdcuARoD2+X9QI
    -----END CERTIFICATE-----
    """

const CaClientLeafPem: str = """
    -----BEGIN CERTIFICATE-----
    MIIBNjCB6aADAgECAgELMAUGAytlcDAeMRwwGgYDVQQDExNUZXN0IENsaWVudCBS
    b290IENBMCAXDTAwMDEwMTAwMDAwMFoYDzIyMDAwMTAxMDAwMDAwWjAgMR4wHAYD
    VQQDExVkZXZpY2UtNDIuY2xpZW50LnRlc3QwKjAFBgMrZXADIQCNLqKmJgf6gIKi
    gCtkyfls0KISVroXW3KJy5JPKj5iI6NIMEYwDgYDVR0PAQH/BAQDAgeAMBMGA1Ud
    JQQMMAoGCCsGAQUFBwMCMB8GA1UdIwQYMBaAFOl80kWb8AibxNeRu4THHGckFJpX
    MAUGAytlcANBADIXC2ucLsHh0iHcyYP0XfgXrCbIqodRLiS4vjUcSUe+8waD5Hft
    AhlAywAp8N3UuXCNm1O2C298JU5K/fuwpAY=
    -----END CERTIFICATE-----
    """

const CaWrongEkuLeafPem: str = """
    -----BEGIN CERTIFICATE-----
    MIIBNjCB6aADAgECAgEMMAUGAytlcDAeMRwwGgYDVQQDExNUZXN0IENsaWVudCBS
    b290IENBMCAXDTAwMDEwMTAwMDAwMFoYDzIyMDAwMTAxMDAwMDAwWjAgMR4wHAYD
    VQQDExV3cm9uZy1la3UuY2xpZW50LnRlc3QwKjAFBgMrZXADIQCwYtB8IJ9NiENY
    jl6ZsnzH1ZgxbA38D1jbCzKTzYtx26NIMEYwDgYDVR0PAQH/BAQDAgeAMBMGA1Ud
    JQQMMAoGCCsGAQUFBwMBMB8GA1UdIwQYMBaAFOl80kWb8AibxNeRu4THHGckFJpX
    MAUGAytlcANBABREXnBwUnjv1m8Tlh6zjwudn4fLFyF/feGi2Ih2YT6M7kUhwjgm
    XtwC7RCgAfmlqHLvakNDABpt/Er6UuTaCA0=
    -----END CERTIFICATE-----
    """

const CaRogueLeafPem: str = """
    -----BEGIN CERTIFICATE-----
    MIIBMjCB5aADAgECAgENMAUGAytlcDAeMRwwGgYDVQQDExNUZXN0IFNlcnZlciBS
    b290IENBMCAXDTAwMDEwMTAwMDAwMFoYDzIyMDAwMTAxMDAwMDAwWjAcMRowGAYD
    VQQDExFyb2d1ZS5jbGllbnQudGVzdDAqMAUGAytlcAMhAB+5YoLQTt7g6bqLG1Q2
    xKEaQDcrxJdblm6ENc5YPzfGo0gwRjAOBgNVHQ8BAf8EBAMCB4AwEwYDVR0lBAww
    CgYIKwYBBQUHAwIwHwYDVR0jBBgwFoAUlsnVw4u9GSVyUQfrdboY+w15Ez8wBQYD
    K2VwA0EAMQBzmk0aHz/ITJV9aUn2gyPirQPKIEknB8CZN0OVnZy87mL2wY0n+fKo
    LUcOHsW8KGBna4S4HO1cI980QbJ5AA==
    -----END CERTIFICATE-----
    """

// CaWallTimeSecs is 2026-01-01T00:00:00Z, well inside the 2000-2200 test certs.
const CaWallTimeSecs: i64 = 1_767_225_600

test "x509.VerifyClient accepts clientAuth chains and rejects serverAuth-only and untrusted chains" (sys: &System) {
    a := sys.arena
    io := sys.io
    now := time.FromUnix(CaWallTimeSecs, 0)
    roots_list := try ParsePem(a, CaClientRootPem)
    roots := roots_list.Done()
    pool := Pool.New(roots[..])

    ok_list := try ParsePem(a, CaClientLeafPem)
    ok_chain := ok_list.Done()
    try VerifyClient(a, io, ok_chain[..], &pool, now)
    subj := try ok_chain[0].Subject(a)
    Assert(subj == "CN=device-42.client.test")

    // A clientAuth-only certificate must fail server authentication.
    var saw_bad_usage := false
    Verify(a, io, ok_chain[..], &pool, now, "") else e {
        saw_bad_usage = match e {
            BadUsage { true }
            _ { false }
        }
    }
    Assert(saw_bad_usage)

    // A serverAuth-only certificate must fail VerifyClient with BadUsage.
    wrong_list := try ParsePem(a, CaWrongEkuLeafPem)
    wrong_chain := wrong_list.Done()
    var wrong_eku := false
    VerifyClient(a, io, wrong_chain[..], &pool, now) else e {
        wrong_eku = match e {
            BadUsage { true }
            _ { false }
        }
    }
    Assert(wrong_eku)

    // A clientAuth certificate from an untrusted CA must fail UnknownAuthority.
    rogue_list := try ParsePem(a, CaRogueLeafPem)
    rogue_chain := rogue_list.Done()
    var untrusted := false
    VerifyClient(a, io, rogue_chain[..], &pool, now) else e {
        untrusted = match e {
            UnknownAuthority { true }
            _ { false }
        }
    }
    Assert(untrusted)
}
