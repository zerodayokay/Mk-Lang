// Why: a new capture or normalization for every item can silently
// retain all earlier results.
// What: dense matches over multibyte text and repeated collation.
// How: separate the prepared search from the capture arena, and the
// collation table from scratch. Compare the same pairs on both paths.

import ecmaregex
import intl.blob
import intl.collator
import intl.locale
import std.mem
import std.text.wtf8

Matches(w: mut Writer, c: &mem.Counting, a: &Arena): ecmaregex.Error|WriteError!void {
    var text := Text.New(a)
    for _ in 0..1024 {
        try text.Push("A😀é")
    }
    re := try ecmaregex.Compile(a, "(.)", "gu")
    var work := try Arena.NewIn(c.Alloc())
    defer work.Free()
    var one := try Arena.NewIn(c.Alloc())
    defer one.Free()
    var it := try re.MatchesWtf8(&work, wtf8.Wtf8.FromStr(text.Str()), 0)
    begin := Start.Now(c)
    var items := 0
    var sum := 0
    for m := try it.Next(&one) {
        items += 1
        sum += m.byte_start * 3 + m.byte_end
        one.Reset()
    }
    try Print(w, "matches items={items} checksum={sum}", (items, sum))
    try Retained(w, c, begin)
}

Collation(
    w: mut Writer,
    a: &Arena,
    use_keys: bool,
): OutOfMemory|WriteError|locale.InvalidLocale!void {
    p := blob.BakedFull()
    loc := try locale.LookupMatcher(a, &p, &["en-u-kn"], "en")
    order := try collator.Collator.New(a, &p, &loc, collator.CollatorOptions.Default())
    names := ["item 10", "item 2", "item 02", "Åke", "Ake", "Zoë", "Zoe", "Zoe"]
    var space: [65536]u8 = Zero()
    fixed := mem.Fixed.New(mut space[..])
    c := mem.Counting.New(fixed.Alloc())
    var scratch := try Arena.NewIn(c.Alloc())
    onerr scratch.Free()
    var ar := try Arena.NewIn(c.Alloc())
    onerr ar.Free()
    try Compare(w, &ar, mut scratch, &c, &order, names[..], use_keys)
    ar.Free()
    scratch.Free()
    try After(w, &c)
}

Compare(
    w: mut Writer,
    ar: &Arena,
    scratch: mut Arena,
    c: &mem.Counting,
    order: &collator.Collator,
    names: []str,
    use_keys: bool,
): WriteError|OutOfMemory!void {
    var keys := List[collator.SortKey].New(ar)
    if use_keys {
        for name in names {
            try keys.Push(try order.SortKey(ar, &scratch, name))
            scratch.Reset()
        }
    }
    begin := Start.Now(c)
    var sum := 0
    var pairs := 0
    for _ in 0..32 {
        for i in 0..names.Len() {
            for j in 0..names.Len() {
                result := if use_keys {
                    keys[i].Compare(&keys[j]).Must()
                } else {
                    try order.Compare(&scratch, names[i], names[j])
                }
                pairs += 1
                sum += pairs * (1 + result)
                scratch.Reset()
            }
        }
    }
    name := if use_keys { "keys" } else { "collation" }
    try Print(
        w,
        "{name} items={pairs} checksum={sum} keys={count}",
        (name, pairs, sum, count: keys.Len()),
    )
    try Retained(w, c, begin)
}
