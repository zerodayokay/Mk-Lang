// Why: records combine CSV framing, text processing and nested metadata.
// What: Entry, DecodeEntry and the input error types.
// How: parse one record in a scratch arena. Reduce every borrowed value to
// a number, a flag or a fixed-size digest before another refill can occur.

import std.compress
import std.csv
import std.encoding
import std.hash
import std.json
import std.regex
import std.text

// All limits are applied to bytes. A field may contain a compressed JSON
// object, so there are separate limits before and after inflation.
const FieldBudget = 8192
const MetadataBudget = 4096
const MemoBudget = 256
const TransferLimit = 1_000_000
const AccountsPerCurrency = 1000
const CurrencyCount = 3
const AmountLimit: i64 = 1_000_000_000
const Heading = ["sequence", "account", "currency", "cents", "details"]

// The caller receives only a reason from a closed vocabulary. No bytes
// read from a field reach a terminal on the diagnostic path.
error Rejected(line: i64, reason: str)
type InputError = Rejected | OutOfMemory | ReadError

struct Entry {
    line: i64
    sequence: i64
    account: int
    currency: int
    cents: i64
    reference: i64
    urgent: bool
    memo: [32]u8
}

struct Details {
    export reference: i64
    export memo: str
    export urgent: ?bool
}

gen json.Codec(Details)

struct AccountPattern {
}

gen regex.Matcher(AccountPattern, r"^AC[0-9]{3}$")

// The numeric spelling is canonical. In particular, +1, 01 and -0 do
// not give a second representation for a transaction identifier.
Decimal(s: str): ?i64 {
    if s.Len() == 0 || s.Len() > 20 || s.StartsWith("+") {
        return none
    }
    if s.StartsWith("-0") || (s.Len() > 1 && s.StartsWith("0")) {
        return none
    }
    n := s.ParseInt() else {
        return none
    }
    return some(n)
}

Account(s: str): ?int {
    if s.Len() != 5 || !AccountPattern.IsMatch(s) {
        return none
    }
    n := s[2..].ParseInt() else {
        return none
    }
    return some(Cast[int](n))
}

Currency(s: str): ?int {
    return match s {
        "EUR" { some(0) }
        "GEL" { some(1) }
        "USD" { some(2) }
        _ { none }
    }
}

CurrencyName(id: int): str {
    return match id {
        0 { "EUR" }
        1 { "GEL" }
        2 { "USD" }
        _ { Panic("invalid internal currency code") }
    }
}

// The z: transport uses canonical unpadded URL base64 and one complete
// zlib stream. A length limit on the encoded field alone would allow a
// short source to expand to a much larger string.
Metadata(a: &Arena, s: str, line: i64): InputError!str from a, s {
    if !s.StartsWith("z:") {
        if s.Len() > MetadataBudget {
            fail Rejected(line: line, reason: "metadata limit")
        }
        return s
    }
    payload := encoding.Base64Decode(a, s[2..], encoding.Base64UrlRaw) else err {
        match err {
            OutOfMemory { fail OutOfMemory }
            _ { fail Rejected(line: line, reason: "base64") }
        }
    }
    bytes := compress.Unzlib(a, payload, MetadataBudget) else err {
        match err {
            OutOfMemory { fail OutOfMemory }
            compress.TooLarge { fail Rejected(line: line, reason: "metadata limit") }
            _ { fail Rejected(line: line, reason: "zlib") }
        }
    }
    return str.From(bytes) else {
        fail Rejected(line: line, reason: "metadata utf8")
    }
}

// Compare memo text by canonical equivalence, keeping case, spacing and
// punctuation significant. No control bytes are allowed in the memo.
MemoDigest(a: &Arena, memo: str, line: i64): InputError![32]u8 {
    if memo.Len() == 0 || memo.Len() > MemoBudget {
        fail Rejected(line: line, reason: "memo length")
    }
    for b in memo.AsBytes() {
        if b < 32 || b == 127 {
            fail Rejected(line: line, reason: "memo control")
        }
    }
    normal := try text.Normalize(a, memo, text.Form.Nfc)
    if normal.Len() > MemoBudget {
        fail Rejected(line: line, reason: "memo length")
    }
    return hash.Sha256(normal.AsBytes())
}

ReadDetails(a: &Arena, raw: str, line: i64): InputError!Details from a {
    s := try Metadata(a, raw, line)
    var options := json.DecodeOptions.Default()
    options.max_depth = 4
    options.max_keys = 3
    options.reject_duplicate_keys = true
    options.reject_unknown_keys = true
    return Details.ParseJsonWith(a, s, options) else err {
        match err {
            OutOfMemory { fail OutOfMemory }
            json.DuplicateKey(offset: _) { fail Rejected(line: line, reason: "duplicate key") }
            json.TooManyKeys(offset: _) { fail Rejected(line: line, reason: "key limit") }
            json.UnknownKey(offset: _) { fail Rejected(line: line, reason: "unknown key") }
            json.Depth(offset: _) { fail Rejected(line: line, reason: "metadata depth") }
            json.Mismatch(offset: _) { fail Rejected(line: line, reason: "metadata type") }
            _ { fail Rejected(line: line, reason: "json") }
        }
    }
}

Field(r: &csv.Record, index: int): Rejected!str from r {
    return r.Field(index) else {
        fail Rejected(line: r.Line(), reason: "field utf8")
    }
}

Header(r: &csv.Record): Rejected!void {
    if r.Len() != Heading.Len() {
        fail Rejected(line: r.Line(), reason: "header")
    }
    for i in 0..Heading.Len() {
        name := try Field(r, i)
        if name != Heading[i] {
            fail Rejected(line: r.Line(), reason: "header")
        }
    }
}

DecodeEntry(a: &Arena, r: &csv.Record): InputError!Entry {
    line := r.Line()
    if r.Len() != Heading.Len() {
        fail Rejected(line: line, reason: "columns")
    }
    seq := Decimal(try Field(r, 0)) else {
        fail Rejected(line: line, reason: "sequence spelling")
    }
    id := Account(try Field(r, 1)) else {
        fail Rejected(line: line, reason: "account")
    }
    currency := Currency(try Field(r, 2)) else {
        fail Rejected(line: line, reason: "currency")
    }
    amount := Decimal(try Field(r, 3)) else {
        fail Rejected(line: line, reason: "amount spelling")
    }
    if amount == 0 || amount < -AmountLimit || amount > AmountLimit {
        fail Rejected(line: line, reason: "amount range")
    }
    details := try ReadDetails(a, try Field(r, 4), line)
    hash_bytes := try MemoDigest(a, details.memo, line)
    return Entry(
        line: line,
        sequence: seq,
        account: id,
        currency: currency,
        cents: amount,
        reference: details.reference,
        urgent: details.urgent else { false },
        memo: hash_bytes,
    )
}
