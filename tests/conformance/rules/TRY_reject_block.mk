// verdict: reject E0209 E0310 E0801 E0802 E0804 E0805 E0806
// rule: REF-160
// note: a line of a try block is judged as the line with its own try: a dropped value, a block as the value of an arm, an error outside the set, an inner fallible call, a call that cannot fail, a body that ends without its result, a try in a defer
error Bad
error Other

Get(i: int): Bad!int {
    if i > 1 {
        fail Bad
    }
    return i
}

Put(i: int): Bad!void {
    if i > 1 {
        fail Bad
    }
}

Safe(i: int): int {
    return i
}

Lines(): Bad!void {
    var x := 0
    try {
        x = Safe(1) // <- E0804
        Get(3)      // <- E0209
        Put(Get(1)) // <- E0802
    }
    try Put(x)
}

Set(): Other!void {
    try {
        Put(1) // <- E0801
    }
}

Cleanup(): Bad!void {
    defer {
        try {
            Put(1) // <- E0806
        }
    }
}

Arm(c: bool): Bad!int {
    v := if c {
        try { // <- E0310
            Put(1)
            _ = Get(1)
        }
    } else {
        1
    }
    return v
}

End(): Bad!int {
    try {
        Put(1)
    }
} // <- E0805
