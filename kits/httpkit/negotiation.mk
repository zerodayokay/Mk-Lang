// Why: a coding named on a later line can override a wildcard.
// What: Accept-Encoding selection over all received lines.
// How: compare exact thousandths. The most restrictive repeated weight wins.

import syntax
import std.ascii
import std.http

Weight(s: str): Invalid!int {
    if s.Len() == 0 || s.Len() > 5 { fail Invalid(problem: Problem.Quality) }
    first := s.Byte(0)
    if first != b'0' && first != b'1' { fail Invalid(problem: Problem.Quality) }
    if s.Len() > 1 && s.Byte(1) != b'.' { fail Invalid(problem: Problem.Quality) }
    var value := if first == b'1' { 1000 } else { 0 }
    if s.Len() == 1 { return value }
    var unit := 100
    for i in 2..s.Len() {
        c := s.Byte(i)
        if !ascii.IsDigit(c) || (first == b'1' && c != b'0') {
            fail Invalid(problem: Problem.Quality)
        }
        value += int(c - b'0') * unit
        unit /= 10
    }
    return value
}

CodingEntry(item: str): Invalid!(name: str, q: int) from item {
    if pair := item.SplitOnce(";") {
        name := syntax.TrimOWS(pair.before)
        opt := syntax.TrimOWS(pair.after)
        if !syntax.IsToken(name) || opt.Len() < 2 || ascii.Lower(opt.Byte(0)) != b'q' || opt.Byte(1) != b'=' {
            fail Invalid(problem: Problem.Coding)
        }
        return (name, q: try Weight(opt[2..]))
    }
    if !syntax.IsToken(item) { fail Invalid(problem: Problem.Coding) }
    return (name: item, q: 1000)
}

/// The weight of a concrete content coding in thousandths, including
/// identity. Missing Accept-Encoding permits every coding. An empty field
/// permits only identity. An explicit weight overrides the wildcard. Use
/// the lowest weight for duplicates. Malformed tokens or weights fail.
/// Reads all lines once without allocation. Values are never combined.
export EncodingQuality(headers: []http.Header, name: str): Invalid!int {
    if !syntax.IsToken(name) || name == "*" { fail Invalid(problem: Problem.Coding) }
    var present := false
    var exact := -1
    var any := -1
    for line in http.Values(headers, "Accept-Encoding") {
        present = true
        for part in line.Split(",") {
            item := syntax.TrimOWS(part)
            if item.Len() == 0 { continue }
            (name: token, q) := try CodingEntry(item)
            if token == "*" {
                if any < 0 || q < any { any = q }
            } else if syntax.Equal(name, token) {
                if exact < 0 || q < exact { exact = q }
            }
        }
    }
    if exact >= 0 { return exact }
    if !present { return 1000 }
    if syntax.Equal(name, "identity") { return if any == 0 { 0 } else { 1000 } }
    return if any < 0 { 0 } else { any }
}

/// Select the first offer with the highest positive weight or none when
/// all offers are refused. Include identity if an uncoded response is
/// possible. The result borrows offers. Each offer costs one field scan,
/// with constant space and no allocation. Invalid has the same meaning
/// as for EncodingQuality. An empty offer list reads no fields.
export SelectEncoding(headers: []http.Header, offers: []str): Invalid!?str from offers {
    var best := 0
    var choice: ?str = none
    for offer in offers {
        q := try EncodingQuality(headers, offer)
        if q > best {
            best = q
            choice = some(offer)
        }
    }
    return choice
}
