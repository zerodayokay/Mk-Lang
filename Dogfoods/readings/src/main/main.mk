// Why: imports from different recorders need consistent identifiers,
// calibrated values and exact charges.
// What: a local meter-reading verifier and conversion tool.
// How: bound the input, check a complete batch before emitting a report
// and use a separate arena for temporary values.

import std.json
import std.decimal
import std.uuid
import std.binary

error Invalid
error Inconsistent
error Sequence
type Problem = binary.Bounds | Invalid | Inconsistent | Sequence | OutOfMemory | WriteError |
    json.Error | decimal.Syntax | decimal.InvalidScale | decimal.Overflow |
    uuid.BadLength | uuid.BadSeparator | uuid.BadDigit | uuid.TooSmall

Run(sys: &System, a: &Arena): Problem!void {
    args := sys.args
    if args.Len() < 3 {
        fail Invalid
    }
    match args[1] {
        "read" | "strict" {
            if args.Len() != 3 && args.Len() != 4 { fail Invalid }
            var limit := 4096
            if args.Len() == 4 {
                n := try Unsigned(args[3])
                if n > 4096 { fail Invalid }
                limit = Cast[int](n)
            }
            report := try Batch(a, sys.heap, args[2], args[1] == "strict", limit)
            try report.Show(sys)
        }
        "quote" { try Quote(sys) }
        "day" { try Day(sys) }
        "share" { try ShareOf(sys) }
        "decimal" { try Digits(sys) }
        "convert" { try Convert(sys, a) }
        "frame" { try Encode(sys) }
        "unframe" { try Decode(sys) }
        "label" { try Label(sys, a) }
        "audit" { try Audit(sys, a) }
        "replay" { try Replay(sys, a) }
        "spool" { try Spool(sys) }
        "id" { try Identify(sys) }
        _ { fail Invalid }
    }
}

export Main(sys: &System): int {
    if sys.args.Len() == 2 && sys.args[1] == "--help" {
        sys.Print("readings read|strict RECORDS [MAX_RECORDS]\n") else return 4
        sys.Print("readings quote PREVIOUS CURRENT UNIT_PRICE\n") else return 4
        sys.Print("readings day DAY OFFSET_SECONDS\n") else return 4
        sys.Print("readings share COUNT FACTOR CREDIT DIVISOR\n") else return 4
        sys.Print("readings decimal READING PLACES\n") else return 4
        sys.Print("readings convert READING\n") else return 4
        sys.Print("readings frame le|be CHANNEL BIAS STAMP\n") else return 4
        sys.Print("readings unframe le|be HEX\n") else return 4
        sys.Print("readings label HEX_UTF8\n") else return 4
        sys.Print("readings audit plain|clock|sink LABEL VALUE\n") else return 4
        sys.Print("readings replay INTERVALS PROPOSED\n") else return 4
        sys.Print("readings spool BYTE_BUDGET SAMPLES\n") else return 4
        sys.Print("readings id UUID [BUFFER]\n") else return 4
        return 0
    }
    var a := Arena.New(sys.heap) else return 4
    defer a.Free()
    Run(sys, &a) else e {
        reason := match e {
            binary.Bounds { "short frame" }
            Inconsistent { "inconsistent result" }
            OutOfMemory { "allocation failed" }
            WriteError { "write failed" }
            Sequence { "out of sequence" }
            decimal.Syntax { "invalid decimal" }
            decimal.Overflow { "amount overflow" }
            decimal.InvalidScale { "invalid scale" }
            uuid.BadLength { "identifier length" }
            uuid.BadSeparator { "identifier separator" }
            uuid.BadDigit { "identifier digit" }
            uuid.TooSmall { "identifier buffer" }
            json.Syntax { "invalid JSON" }
            json.DuplicateKey { "duplicate key" }
            json.UnknownKey { "unknown key" }
            json.TooManyKeys { "too many keys" }
            json.Depth { "depth limit" }
            json.Mismatch { "record shape" }
            _ { "invalid argument" }
        }
        sys.PrintErr("readings: {reason}\n", (reason)) else return 4
        match e {
            Inconsistent { return 3 }
            OutOfMemory | WriteError { return 4 }
            _ { return 2 }
        }
    }
    return 0
}
