// verdict: reject E0306
// note: alternatives that leave nothing out ask nothing
Any(o: ?int): bool {
    return o is some(_) | none // <- E0306
}
