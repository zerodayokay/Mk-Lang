error Stopped

Step(log: mut int, which: int): Stopped!void {
    defer {
        *log = *log * 10 + 4
    }
    {
        defer {
            *log = *log * 10 + 3
        }
        onerr {
            *log = *log * 10 + 2
        }
        defer {
            *log = *log * 10 + 1
        }
        if which == 1 {
            return
        }
        if which == 2 {
            fail Stopped
        }
        if which == 3 {
            try Stop()
        }
    }
    Assert(*log == 13)
}

Stop(): Stopped!void {
    fail Stopped
}

CheckLoop() {
    var n := 0
    for i in 0..3 {
        {
            defer {
                n += 1
            }
            if i == 0 {
                continue
            }
            break
        }
    }
    Assert(n == 2)
}

export Main(sys: &System): WriteError!void {
    for i in 0..4 {
        var n := 0
        Step(mut n, i) else {
            Assert(i >= 2)
            Assert(n == 1234)
            continue
        }
        Assert(i < 2)
        Assert(n == 134)
    }
    CheckLoop()
    try sys.Print("all exit tests passed\n")
}
