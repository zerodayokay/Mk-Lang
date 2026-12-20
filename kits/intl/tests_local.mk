// Why: English fallback patterns can obscure missing locale data.
// What: golden strings and part boundaries for lari and weekday dates.
// How: compare UTF-8 bytes including nonbreaking spaces on 2 April 2026.

import datetime
import locale
import number

CheckLari(
    a: &Arena,
    tag: str,
    disp: number.CurrencyDisplay,
    expected: str,
): locale.InvalidLocale|OutOfMemory!void {
    p := BakedFull()
    req: [1]str = [tag]
    loc := try locale.LookupMatcher(a, &p, &req, "en")
    var opts := number.NumberOptions.Default()
    opts.style = number.NumberStyle.Currency
    opts.currency = "GEL"
    opts.currency_display = disp
    fmt := number.NumberFormat.New(&p, &loc, opts)
    Assert(try fmt.FormatI64(a, 5) == expected)
    parts := try fmt.FormatI64ToParts(a, 5)
    var t := Text.New(a)
    for part in parts {
        try t.Push(part.value)
    }
    Assert(t.Done() == expected)
}

test "CLDR local lari symbol and narrow symbol" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    try CheckLari(&a, "ka-GE", number.CurrencyDisplay.Symbol, "5,00\u{a0}₾")
    try CheckLari(&a, "ka", number.CurrencyDisplay.NarrowSymbol, "5,00\u{a0}₾")
}

test "CLDR local lari name" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    try CheckLari(&a, "ka", number.CurrencyDisplay.Name, "5,00 ქართული ლარი")
}

test "CLDR local currency spacing is a literal beside digits" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    try CheckLari(&a, "en-US", number.CurrencyDisplay.Symbol, "GEL\u{a0}5.00")
    try CheckLari(&a, "en-US", number.CurrencyDisplay.Code, "GEL\u{a0}5.00")
    try CheckLari(&a, "en-US", number.CurrencyDisplay.NarrowSymbol, "₾5.00")
    try CheckLari(&a, "ka", number.CurrencyDisplay.Code, "5,00\u{a0}GEL")
    for p in [BakedFull(), BakedMinimal()] {
        req: [1]str = ["en-US"]
        loc := try locale.LookupMatcher(&a, &p, &req, "en")
        var opts := number.NumberOptions.Default()
        opts.style = number.NumberStyle.Currency
        opts.currency = "USD"
        opts.currency_display = number.CurrencyDisplay.Code
        opts.currency_sign = number.CurrencySign.Accounting
        fmt := number.NumberFormat.New(&p, &loc, opts)
        Assert(try fmt.FormatI64(&a, -5) == "(USD\u{a0}5.00)")
        parts := try fmt.FormatI64ToParts(&a, 5)
        Assert(parts.Len() == 5)
        Assert(parts[0].kind == number.PartKind.Currency && parts[0].value == "USD")
        Assert(parts[1].kind == number.PartKind.Literal && parts[1].value == "\u{a0}")
        Assert(parts[2].kind == number.PartKind.Integer && parts[2].value == "5")
        opts.currency_display = number.CurrencyDisplay.Symbol
        Assert(try number.NumberFormat.New(&p, &loc, opts).FormatI64(&a, 5) == "$5.00")
    }
}

CheckThursday(a: &Arena, tag: str, expected: str): locale.InvalidLocale|OutOfMemory!void {
    p := BakedFull()
    req: [1]str = [tag]
    loc := try locale.LookupMatcher(a, &p, &req, "en")
    var opts := datetime.DateTimeOptions.Default()
    opts.weekday = datetime.FieldWidth.Long
    opts.month = datetime.FieldWidth.Long
    opts.day = datetime.FieldWidth.Numeric
    fmt := try datetime.DateTimeFormat.New(a, &p, &loc, opts)
    Assert(try fmt.FormatEpochMs(a, 1_775_088_000_000) == expected)
}

test "CLDR local German weekday and month" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    try CheckThursday(&a, "de-DE", "Donnerstag, 2. April")
}

test "CLDR local Japanese weekday and month" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    try CheckThursday(&a, "ja-JP", "4月2日木曜日")
}

test "CLDR local Georgian weekday and month" (sys: &System) {
    var a := try Arena.New(sys.heap)
    defer a.Free()
    try CheckThursday(&a, "ka-GE", "ხუთშაბათი, 2 აპრილი")
}
