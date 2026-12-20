// Why: the currency boundary can include several Unicode scalars.
// What: check both edges and an existing separator.
// How: call the same predicate as part formatting after digit translation.

test "CLDR local currency boundaries use adjacent Unicode categories" {
    Assert(NeedsCurrencySpace("GEL", "5", true))
    Assert(NeedsCurrencySpace("ლარი", "٥", true))
    Assert(NeedsCurrencySpace("€A", "0", true))
    Assert(!NeedsCurrencySpace("A€", "0", true))
    Assert(NeedsCurrencySpace("A€", "५", false))
    Assert(!NeedsCurrencySpace("€A", "5", false))
    Assert(!NeedsCurrencySpace("€", "5", true))
    Assert(!NeedsCurrencySpace("USD", "５年", false))
    Assert(!NeedsCurrencySpace("USD", "\u{a0}", true))
    Assert(!NeedsCurrencySpace("USD ", "5", true))
}
