// verdict: ok
// rule: REF-161
// note: in a const initializer `[v; n]` is a static slice wherever `[a, b]` is: at the top, in parentheses, after `&`, nested, as a field and as an argument
struct Table {
    rows: [][]u8
    pad: []u8
}

Sum(xs: []int): int {
    var n := 0
    for x in xs {
        n += x
    }
    return n
}

const Width: int = 4
const Zeros: []u8 = [0; 64]
const Ones: []int = &[1; Width]
const Maybe: ?[]u8 = some(([7; 3]))
const T: Table = Table(rows: [[1; 2], [1, 2], []], pad: [b' '; Width])
const Same: [][]u8 = [[7; 3]; 2]
const Total: int = Sum([5; Width]) + Sum(Ones)
const Empties: []u8 = [0; 0]

Spare(): int {
    return Zeros.Len() + Total + T.pad.Len() + Same[1].Len() + Empties.Len()
}
