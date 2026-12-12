// Why: imports must be reproducible from pipes with a bounded memory
// footprint and machine-readable outcomes.
// What: Main, command decoding, and the status convention.
// How: validate all arguments before touching stdin, then run under an
// allocator budget. Only a completely reconciled stream reaches a report.

import std.mem

const Overview = """
    ledgercheck check
    ledgercheck receipt
    ledgercheck balances [EUR|GEL|USD]
    ledgercheck verify SHA256
    ledgercheck sample PAIRS [packed]
    ledgercheck stress PAIRS CHUNK
    """

const MemoryBudget = 4 * 1024 * 1024
const ChunkLimit = 16_384

enum Action {
    Check
    Receipt
    Balances(code: ?int)
    Verify(expected: [32]u8)
    Sample(count: int, packed: bool)
    Stress(count: int, chunk: int)
}

error Usage
type RunError = Usage | InputError | WriteError

Size(arg: str, minimum: int, maximum: int): Usage!int {
    n := Decimal(arg) else {
        fail Usage
    }
    if n < i64(minimum) || n > i64(maximum) {
        fail Usage
    }
    return Cast[int](n)
}

Command(a: &Arena, args: []str): Usage|OutOfMemory!Action {
    if args.Len() < 1 || args.Len() > 3 {
        fail Usage
    }
    match args[0] {
        "check" {
            if args.Len() != 1 {
                fail Usage
            }
            return Action.Check
        }
        "receipt" {
            if args.Len() != 1 {
                fail Usage
            }
            return Action.Receipt
        }
        "balances" {
            if args.Len() == 1 {
                return Action.Balances(code: none)
            }
            if args.Len() != 2 {
                fail Usage
            }
            code := Currency(args[1]) else {
                fail Usage
            }
            return Action.Balances(code: some(code))
        }
        "verify" {
            if args.Len() != 2 {
                fail Usage
            }
            expected := try DigestBytes(a, args[1]) else {
                fail Usage
            }
            return Action.Verify(expected: expected)
        }
        "sample" {
            if args.Len() < 2 {
                fail Usage
            }
            packed := args.Len() == 3
            if packed && args[2] != "packed" {
                fail Usage
            }
            n := try Size(args[1], 0, SampleLimit)
            return Action.Sample(count: n, packed: packed)
        }
        "stress" {
            if args.Len() != 3 {
                fail Usage
            }
            n := try Size(args[1], 0, TransferLimit)
            chunk := try Size(args[2], 1, ChunkLimit)
            return Action.Stress(count: n, chunk: chunk)
        }
        _ { fail Usage }
    }
}

Run(sys: &System, budget: &mem.Limit): RunError!int {
    var arena := try Arena.NewIn(budget.Alloc())
    defer arena.Free()
    action := try Command(&arena, sys.args[1..])
    var out := sys.Stdout()
    match action {
        .Sample(count, packed) {
            try Sample(mut out, &arena, count, packed)
            try out.Flush()
            return 0
        }
        .Stress(count, chunk) {
            journal := try Stress(sys.io, &arena, count, chunk)
            try Summary(mut out, &arena, &journal)
            try out.Flush()
            return 0
        }
        _ {}
    }
    var r := sys.Stdin()
    journal := try Reconcile(&arena, mut r)
    var status := 0
    match action {
        .Check {
            try Summary(mut out, &arena, &journal)
        }
        .Receipt {
            try Receipt(mut out, &arena, &journal)
        }
        .Balances(code) {
            try Statement(mut out, &arena, &journal, code)
        }
        .Verify(expected) {
            status = try CheckDigest(mut out, &journal, &expected)
        }
        _ { Panic("generator action reached the reader") }
    }
    try out.Flush()
    return status
}

Explain(w: mut Writer, error_value: RunError): WriteError!int {
    match error_value {
        Usage {
            try w.Str(Overview)
            return 2
        }
        Rejected(line, reason) {
            try Print(w, "line {line} {reason}\n", (line, reason))
            return 3
        }
        ReadError {
            try w.Str("input failed\n")
            return 4
        }
        WriteError {
            try w.Str("output failed\n")
            return 4
        }
        OutOfMemory {
            try w.Str("memory budget exhausted\n")
            return 5
        }
    }
}

export Main(sys: &System): int {
    budget := mem.Limit.New(sys.heap.Alloc(), MemoryBudget)
    status := Run(sys, &budget) else err {
        var errors := sys.Stderr()
        Explain(mut errors, err) else { 4 }
    }
    Assert(budget.Bytes() == 0)
    return status
}
