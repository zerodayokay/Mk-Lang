// verdict: reject E0101
// note: `some` alone is no pattern: it would be a new name, true for every value
Has(o: ?int): bool {
    return o is some // <- E0101
}
