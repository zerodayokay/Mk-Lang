// Why: a cookie date has internal separators and attributes may repeat.
// What: borrowed values, exact acceptance limits and matching boundaries.
// How: walk pairs in order and compare recognized attributes independently.

import std.time

test "HTTP Kit cookie fields borrow values and retain order" {
    field := "a=x=z; b=\"quoted\"; a=; c=last"
    var it := try Cookies(field, field.Len())
    first := (try it.Next()).Must()
    second := (try it.Next()).Must()
    third := (try it.Next()).Must()
    Assert((try it.Next()).Must().value == "last")
    Assert((try it.Next()).IsNone() && (try it.Next()).IsNone())
    Assert(first.name == "a" && first.value == "x=z")
    Assert(second.name == "b" && second.value == "\"quoted\"")
    Assert(third.name == "a" && third.value == "")
    match Cookies(field, field.Len() - 1) {
        err(Invalid(problem)) { Assert(problem == Problem.Limit) }
        ok(_) { Assert(false) }
    }
    var bad := try Cookies("ok=1; =missing; other=2", 80)
    Assert((try bad.Next()).Must().value == "1")
    match bad.Next() {
        err(Invalid(problem)) { Assert(problem == Problem.Cookie) }
        ok(_) { Assert(false) }
    }
    Assert((try bad.Next()).IsNone())
}

test "HTTP Kit response cookies preserve independent expiry attributes" {
    line := " x = \"v\"; sEcUre; httponly; Domain=.Example.test; Path=/docs; Max-Age=120; Expires=Sun, 06 Nov 1994 08:49:37 GMT; Max-Age=bad; SameSite=Lax"
    c := try ParseSetCookie(line, line.Len())
    Assert(c.name == "x" && c.value == "\"v\"")
    Assert(c.domain.Must() == "Example.test" && c.path.Must() == "/docs")
    Assert(c.secure && c.http_only && c.max_age.Must() == 120)
    Assert(c.expires.Must().Unix() == (try time.ParseHttpDate(Past)).Unix())
    match ParseSetCookie(line, line.Len() - 1) {
        err(Invalid(problem)) { Assert(problem == Problem.Limit) }
        ok(_) { Assert(false) }
    }
    expired := try ParseSetCookie("a=; Path=/a; path=bad; Expires=x; Max-Age=-1", 80)
    Assert(expired.max_age.Must() == 0 && expired.expires.IsNone() && expired.path.IsNone())
    large := try ParseSetCookie("a=1; Max-Age=9223372036854775808", 80)
    Assert(large.max_age.Must() == 9223372036854775807)
    for raw in ["no-pair", "=", "=1", "a b=1", "a=x,y", "a=\"", "a=\"a b\"", "a=b\r\n",
        "a=b; Path=/a\tb", "a=b; Domain=bad name", "a=b; domain=.", "a=b; Domain=test."] {
        _ = ParseSetCookie(raw, 80) else continue
        Assert(false)
    }
}

test "HTTP Kit cookie domains and paths end at boundaries" {
    Assert(CookieDomainMatch("www.example.TEST", "Example.test"))
    Assert(!CookieDomainMatch("notexample.test", "example.test"))
    Assert(CookieDomainMatch("127.0.0.1", "127.0.0.1"))
    Assert(!CookieDomainMatch("127.0.0.1", "0.1"))
    Assert(!CookieDomainMatch("::ffff:127.0.0.1", "0.1"))
    Assert(!CookieDomainMatch("site.test", ""))
    Assert(DefaultCookiePath("/docs/sub") == "/docs")
    Assert(DefaultCookiePath("/docs") == "/" && DefaultCookiePath("") == "/")
    Assert(CookiePathMatch("/docs/sub", "/docs"))
    Assert(!CookiePathMatch("/docs-old", "/docs"))
    Assert(CookiePathMatch("", "/") && !CookiePathMatch("/docs", ""))
}
