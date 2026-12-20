// Why: an instruction log should replay identically across word sizes and
// storage backends, including the value observed before each change.
// What: a command-line register machine and record inspector.
// How: parse the entire input into a bounded queue, then check each result
// against a separate, single-threaded model before printing the final bank.

import src.guide
import std.sync
import std.vm

const MaxOps = 4096
error Invalid
error Disagree
error Unavailable
type Problem = Invalid | Disagree | Unavailable | OutOfMemory | Canceled | WriteError | vm.Error

/// Unsigned register instructions
export enum Op {
    /// Args: N
    /// Summary: Select register N.
    At
    /// Args: V
    /// Summary: Store V in the active register.
    Set
    /// Args: V
    /// Summary: Exchange the active value and V.
    Swap
    /// Args: V
    /// Summary: Add V modulo the word size.
    Add
    /// Args: V
    /// Summary: Subtract V modulo the word size.
    Sub
    /// Args: V
    /// Summary: Keep the bits shared with V.
    And
    /// Args: V
    /// Summary: Set the bits present in V.
    Or
    /// Args: V
    /// Summary: Toggle the bits present in V.
    Xor
    /// Args: OLD NEW
    /// Summary: Replace OLD with NEW on a match.
    Cas
    /// Args: N
    /// Summary: Copy the active word into register N.
    Copy
    /// Args: V
    /// Summary: Store V in all registers.
    Fill
}

struct Step {
    op: Op
    arg: u64
    replacement: u64
}

gen guide.Operations(Op, Bank, Manual[3])

Operation(token: str): Invalid!Op {
    return Lookup(token) else fail Invalid
}

// Accept the full unsigned range. Reject overflow before either checked
// arithmetic operation, including on the last digit of a 64-bit number.
Number(token: str): Invalid!u64 {
    if token.Len() == 0 || token.Len() > 20 {
        fail Invalid
    }
    var n: u64 = 0
    for b in token.AsBytes() {
        if b < b'0' || b > b'9' {
            fail Invalid
        }
        v := u64(b - b'0')
        if n > (~u64(0) - v) / 10 {
            fail Invalid
        }
        n = n * 10 + v
    }
    return n
}

Width(s: str): Invalid!int {
    match s {
        "8" { return 8 }
        "16" { return 16 }
        "32" { return 32 }
        "64" { return 64 }
        _ { fail Invalid }
    }
}

Mask(bits: int): u64 {
    if bits == 64 {
        return ~u64(0)
    }
    return (u64(1) << bits) - 1
}

Parse(q: &sync.SpinQueue[Step], bits: int, script: str): Invalid|OutOfMemory!void {
    var words := script.Words()
    for token := words.Next() {
        if q.Len() == MaxOps {
            fail Invalid
        }
        op := try Operation(token)
        number := words.Next() else fail Invalid
        arg := try Number(number)
        if op == Op.At || op == Op.Copy {
            if arg >= u64(Registers) {
                fail Invalid
            }
        } else if arg > Mask(bits) {
            fail Invalid
        }
        var replacement: u64 = 0
        if op == Op.Cas {
            next := words.Next() else fail Invalid
            replacement = try Number(next)
            if replacement > Mask(bits) {
                fail Invalid
            }
        }
        try q.Push(Step(op, arg, replacement))
    }
    if q.IsEmpty() {
        fail Invalid
    }
}

Run(sys: &System): Problem!void {
    args := sys.args
    if args.Len() >= 2 && args[1] == "doctor" {
        try Doctor(sys)
        return
    }
    if args.Len() >= 2 && args[1] == "schema" {
        try Schema(sys)
        return
    }
    if args.Len() >= 2 && args[1] == "cache" {
        try Cache(sys)
        return
    }
    if args.Len() >= 2 && args[1] == "order" {
        try Order(sys)
        return
    }
    if args.Len() >= 2 && args[1] == "capacity" {
        try Capacity(sys)
        return
    }
    if args.Len() >= 2 && args[1] == "move" {
        try Move(sys)
        return
    }
    if args.Len() >= 2 && args[1] == "sum" {
        try Sum(sys)
        return
    }
    if args.Len() != 5 || args[1] != "run" {
        fail Invalid
    }
    bits := try Width(args[2])
    q := try sync.SpinQueue[Step].New(sys.heap)
    onerr q.CloseEach(fn(pending: Step) { _ = pending })
    try Parse(&q, bits, args[4])
    bank := try Replay(sys, args[3], bits, &q)
    Assert(q.IsEmpty())
    try bank.Report(sys)
    q.Close()
}

export Main(sys: &System): int {
    if sys.args.Len() == 2 && sys.args[1] == "--help" {
        sys.Print("wordlab cache eager|sparse|aligned SLOTS REQUESTS\n") else return 4
        sys.Print("wordlab order unordered|relaxed|acquire|release|acqrel|seqcst\n") else return 4
        sys.Print("wordlab capacity WORKERS STACK_BYTES REGISTERS\n") else return 4
        sys.Print("wordlab move word|typed SLAB DELTA FIRST CURSOR END\n") else return 4
        sys.Print("wordlab sum try|thread|foreign|pool|channel|inline FIRST STEP COUNT\n") else return 4
        sys.Print("wordlab run 8|16|32|64 local|region|shared|file|mirror SCRIPT\n") else return 4
        if Target.os == Os.Windows {
            sys.Print("Windows also accepts pipe and push for storage\n") else return 4
        }
        sys.Print("wordlab schema plain|ansi [OPERATION]\n") else return 4
        sys.Print("wordlab schema mk [PREFIX]\n") else return 4
        sys.Print("wordlab doctor worker|unwind|observer|report|exit\n") else return 4
        return 0
    }
    Run(sys) else e {
        match e {
            Invalid {
                sys.PrintErr("wordlab: invalid command, width, register or operand\n") else return 4
                return 2
            }
            Disagree {
                sys.PrintErr("wordlab: inconsistent register state\n") else return 4
                return 3
            }
            _ {
                sys.PrintErr("wordlab: resource unavailable\n") else return 4
                return 4
            }
        }
    }
    return 0
}
