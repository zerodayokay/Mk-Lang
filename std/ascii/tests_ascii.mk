// Why: a spare punctuation byte or a high byte classified as a digit
// changes the grammar of every parser using these helpers.
//
// What: all byte values and all ordered pairs, including non-ASCII input.
//
// How: generate expectations from literal alphabets. Compare mixed slices
// and evaluate the same functions during constant evaluation.

const AtBuild = IsDigit(b'9') && IsAlpha(b'K') && Lower(b'Z') == b'z' &&
    HexValue(b'E').Must() == 14 && EqualFold("Mk".AsBytes(), "mK".AsBytes())

test "ASCII classifies all bytes using literal alphabets" {
    Assert(AtBuild)
    upper := "ABCDEFGHIJKLMNOPQRSTUVWXYZ".AsBytes()
    lower := "abcdefghijklmnopqrstuvwxyz".AsBytes()
    hex := "0123456789ABCDEF".AsBytes()
    var expected: [256]u8 = Zero()
    for i in 0..256 {
        c := Cast[u8](i)
        expected[i] = c
        var alpha := false
        for j in 0..upper.Len() {
            if c == upper[j] || c == lower[j] {
                expected[i] = lower[j]
                alpha = true
            }
        }
        Assert(IsAlpha(c) == alpha)
        Assert(Lower(c) == expected[i])
        var value := -1
        for j in 0..hex.Len() {
            if c == hex[j] || j >= 10 && c == lower[j - 10] {
                value = j
            }
        }
        Assert(IsDigit(c) == (value >= 0 && value < 10))
        if v := HexValue(c) {
            Assert(int(v) == value)
        } else {
            Assert(value == -1)
        }
    }
    for i in 0..256 {
        for j in 0..256 {
            x := [Cast[u8](i)]
            y := [Cast[u8](j)]
            Assert(EqualFold(&x, &y) == (expected[i] == expected[j]))
        }
    }
}

test "ASCII fold compares complete slices including zero and high bytes" {
    a: [4]u8 = [b'M', 0, 0xFF, b'K']
    b: [4]u8 = [b'm', 0, 0xFF, b'k']
    Assert(EqualFold(&a, &b))
    Assert(EqualFold(a[..0], b[..0]))
    Assert(!EqualFold(&a, b[..3]) && !EqualFold(a[..3], &b))
    Assert(!EqualFold("Å".AsBytes(), "å".AsBytes()))
    Assert(!EqualFold("abX".AsBytes(), "ABy".AsBytes()))
    Assert(!EqualFold("@".AsBytes(), "`".AsBytes()))
}
