// verdict: ok
// rule: REF-160
// note: a try block is its lines, each with its own try: assignments, discards and calls, inside a loop, a fn literal, a generic function and a value arm, with the linear value an onerr covers moved by the last line
error Full

linear struct Token {
    id: int
}

Token.Close(self) {
    Token(id: _) := self
}

struct Totals {
    sum: int
    last: int
}

Get(i: int): Full!int {
    if i > 9 {
        fail Full
    }
    return i
}

Put(i: int): Full!void {
    if i > 9 {
        fail Full
    }
}

Store(t: Token): Full!void {
    if t.id > 9 {
        fail Full
    }
    t.Close()
}

Same[T: Eq](a: &T, b: &T): Full!bool {
    if !a.Eq(b) {
        fail Full
    }
    return true
}

All(xs: []int, t: mut Totals): Full!int {
    token := Token(id: 1)
    onerr token.Close()
    var row: [2]int = [0; 2]
    try {
        // each line may fail
        t.sum = Get(1)
        t.sum += Get(2)
        row[t.sum - 3] = Get(3)

        _ = Get(4) // dropped
        Put(5)
        Store(token)
    }
    for x in xs {
        if x == 0 {
            continue
        }
        try {
            t.last = Get(x)
            Put(x)
        }
    }
    return row[0]
}

Both[T: Eq](a: &T, b: &T): Full!bool {
    var same := false
    try {
        same = Same(a, b)
        Put(1)
    }
    return same
}

Pick(c: bool): Full!int {
    return if c {
        var n := 0
        try {
            n = Get(1)
            Put(n)
        }
        n
    } else {
        0
    }
}

Run(f: fn(int): Full!int): Full!int {
    return try f(1)
}

Literal(): Full!int {
    return try Run(fn(i: int): Full!int {
        var n := 0
        try {
            n = Get(i)
            Put(n)
        }
        return n
    })
}
