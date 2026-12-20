// Why: treating quoted commas as separators can change the response status.
// What: strong and weak validators, dates, wildcards and method precedence.
// How: combine repeated lines with an independently chosen current revision.

import std.http
import std.time

const Past = "Sun, 06 Nov 1994 08:49:37 GMT"
const Now = "Sun, 06 Nov 1994 08:49:38 GMT"
const Later = "Sun, 06 Nov 1994 08:49:39 GMT"

test "HTTP Kit validators preserve quoted commas and case" {
    tag := try ParseTag("\t W/\"p,q\" ")
    Assert(tag.weak && tag.opaque == "p,q")
    rep := Representation(tag: some("\"p,q\""), modified: none)
    hs := [
        http.Header(name: "If-None-Match", value: "\"P,q\", \"r\""),
        http.Header(name: "if-none-match", value: ", W/\"p,q\", "),
    ]
    Assert(try Preconditions("GET", hs[..1], some(rep)) == Condition.Proceed)
    Assert(try Preconditions("GET", hs[..], some(rep)) == Condition.NotModified)
    Assert(try Preconditions("HEAD", hs[..], some(rep)) == Condition.NotModified)
    Assert(try Preconditions("POST", hs[..], some(rep)) == Condition.PreconditionFailed)
    Assert(try Preconditions("GET", hs[..], none) == Condition.Proceed)
    for candidate in ["W/\"p,q\"", "\"wrong\""] {
        h := [http.Header(name: "If-Match", value: candidate)]
        Assert(try Preconditions("PUT", h[..], some(rep)) == Condition.PreconditionFailed)
    }
    for candidate in ["\"p,q\"o", "\"p,q\", *", "\",", "W/p", "w/\"r\"", "\"a b\"",
        "\"\t\"", "\"p,q\" \"p,q\"", "\"p,q\", \"broken"] {
        h := [http.Header(name: "If-None-Match", value: candidate)]
        _ = Preconditions("GET", h[..], some(rep)) else continue
        Assert(false)
    }
}

test "HTTP Kit date precedence for reads and writes" {
    rep := Representation(tag: some("\"a\""), modified: some(try time.ParseHttpDate(Now)))
    pairs := [
        http.Header(name: "If-Match", value: "\"a\""),
        http.Header(name: "If-Unmodified-Since", value: Past),
        http.Header(name: "If-Modified-Since", value: Later),
        http.Header(name: "If-None-Match", value: "\"b\""),
    ]
    Assert(try Preconditions("GET", pairs[..], some(rep)) == Condition.Proceed)
    Assert(try Preconditions("GET", pairs[..3], some(rep)) == Condition.NotModified)
    Assert(try Preconditions("GET", pairs[1..], some(rep)) == Condition.PreconditionFailed)
    Assert(try Preconditions("GET", pairs[2..3], some(rep)) == Condition.NotModified)
    Assert(try Preconditions("POST", pairs[2..3], some(rep)) == Condition.Proceed)
    hs := [pairs[2], pairs[2]]
    Assert(try Preconditions("GET", hs[..], some(rep)) == Condition.Proceed)
    invalid := [http.Header(name: "If-Modified-Since", value: "yesterday")]
    Assert(try Preconditions("GET", invalid[..], some(rep)) == Condition.Proceed)
    any := [
        http.Header(name: "If-Match", value: "*"),
        http.Header(name: "If-None-Match", value: "*"),
    ]
    untagged := Representation(tag: none, modified: none)
    Assert(try Preconditions("GET", any[..], some(untagged)) == Condition.NotModified)
    Assert(try Preconditions("PUT", any[..1], none) == Condition.PreconditionFailed)
    Assert(try Preconditions("PUT", any[1..], none) == Condition.Proceed)
    dup := [any[0], any[0]]
    match Preconditions("GET", dup[..], some(rep)) {
        err(Invalid(problem)) { Assert(problem == Problem.EntityTag) }
        ok(_) { Assert(false) }
    }
}

test "HTTP Kit If-Range requires a single exact strong validator" {
    rep := Representation(tag: some("\"a\""), modified: some(try time.ParseHttpDate(Now)))
    weak := Representation(tag: some("W/\"a\""), modified: none)
    for value in ["\"a\"", "W/\"a\"", "\"A\"", "broken", "*", Past, Now, Later] {
        h := http.Header(name: "If-Range", value)
        hs := [h, h]
        Assert(AllowRange(hs[..0], rep, false))
        Assert(AllowRange(hs[..1], rep, false) == (value == "\"a\""))
        Assert(AllowRange(hs[..1], rep, true) == (value == "\"a\"" || value == Now))
        Assert(!AllowRange(hs[..], rep, true))
        Assert(!AllowRange(hs[..1], weak, true))
    }
}
