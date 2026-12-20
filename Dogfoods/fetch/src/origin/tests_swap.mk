// Why: an inactive listener has an empty address, and one URL can name
// the same listener several times.
// What: substitutions must preserve UTF-8 and skip empty search text.
// How: expand both ports and mask the exact result again.

test "fetch placeholders repeat and empty listeners do not insert markers" (sys: &System) {
    a := sys.arena
    addrs := Addrs(origin: "127.0.0.1:8010", origin2: "127.0.0.1:8011", tls: "", tls2: "")
    shown := "é{origin} / {origin2} {origin}語"
    text := try Expand(a, shown, &addrs)
    Assert(text == "é127.0.0.1:8010 / 127.0.0.1:8011 127.0.0.1:8010語")
    Assert(try Mask(a, text, &addrs) == shown)
    Assert(try Swap(a, "x", "", "unexpected") == "x")
}
