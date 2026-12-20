// Why: a final register dump can hide an earlier error if a later step
// overwrites the same location.
// What: a scalar interpreter that checks each observed value and the entire
// memory image before the next instruction.
// How: apply the model at full width and mask once. Accumulate the returned
// values independently of the current register, modulo 2^64.

import std.atomic
import std.sync

struct Bank {
    words: [8]u64
    cursor: int
    observed: u64
    hits: int
    misses: int
    steps: int
}

Bank.Update(mut self, mask: u64, step: Step): Change {
    idx := self.cursor
    old := self.words[idx]
    x := step.arg
    match step.op {
        Op.At { self.cursor = Cast[int](x) }
        Op.Set { self.words[idx] = x }
        Op.Fill {
            for i in 0..Registers {
                self.words[i] = x
            }
        }
        Op.Copy { self.words[Cast[int](x)] = old }
        Op.Swap { self.words[idx] = x }
        Op.Add { self.words[idx] = (old +% x) & mask }
        Op.Sub { self.words[idx] = (old -% x) & mask }
        Op.And { self.words[idx] = old & x }
        Op.Or { self.words[idx] = old | x }
        Op.Xor { self.words[idx] = old ^ x }
        Op.Cas {
            if old == x {
                self.words[idx] = step.replacement
                self.hits += 1
            } else {
                self.misses += 1
                return Change(before: old, ok: false)
            }
        }
    }
    match step.op {
        Op.At | Op.Set | Op.Fill | Op.Copy { return Seen(0) }
        _ { return Seen(old) }
    }
}

Bank.Check(&self, data: &atomic.SharedBytes, bits: int): Disagree!void {
    for i in 0..Registers {
        if Read(data, bits, i * (bits / 8)) != self.words[i] {
            fail Disagree
        }
    }
}

Execute(data: &atomic.SharedBytes, bits: int, q: &sync.SpinQueue[Step]): Disagree!Bank {
    var bank := Zero[Bank]()
    Assert(data.Len() >= Registers * bits / 8)
    try bank.Check(data, bits)
    for step := q.Pop() {
        off := bank.cursor * (bits / 8)
        got := Apply(data, bits, off, step)
        want := bank.Update(Mask(bits), step)
        if got.before != want.before || got.ok != want.ok {
            fail Disagree
        }
        bank.observed +%= got.before
        bank.steps += 1
        try bank.Check(data, bits)
    }
    return bank
}

/// Read all registers in index order.
Bank.Cells(&self): []u64 from self {
    return self.words[..]
}

Bank.Report(&self, sys: &System): WriteError!void {
    try sys.Print(
        "steps {steps} observed {sum} matched {hits} missed {misses}\n",
        (steps: self.steps, sum: self.observed, hits: self.hits, misses: self.misses),
    )
    try sys.Print("bank")
    for n in self.Cells() {
        try sys.Print(" {n}", (n))
    }
    try sys.Print("\n")
}
