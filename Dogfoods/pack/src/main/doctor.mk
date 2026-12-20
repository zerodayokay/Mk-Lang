// Why: an installed archiver should be able to check the libraries it
// shipped with, without reading any of the user's files or keys.
// What: pack doctor and an optional choice of one compatibility check.
// How: run fixed records in independent arenas and print only a verdict.

import src.interop

Doctor(sys: &System, options: &DoctorOptions): Error!void {
    only := options.only else { "all" }
    var known := false
    for suite in interop.Suites {
        if only != "all" && suite != only { continue }
        known = true
        interop.Check(sys, suite) else e {
            match e {
                OutOfMemory { fail OutOfMemory }
                _ {
                    try sys.PrintErr("pack doctor: {suite} check failed\n", (suite))
                    fail Failed(code: ExitBad)
                }
            }
        }
        try sys.Print("{suite} ok\n", (suite))
    }
    if !known {
        try sys.PrintErr("pack doctor: choose aes, tags, ed25519, p384, rsa, streams or all\n")
        fail Failed(code: ExitUsage)
    }
}
