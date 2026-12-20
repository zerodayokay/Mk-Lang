// Why: a trace may ask for an invalid memory order or for more workers
// and stack than the host can provide.
// What: two read-only planning queries.
// How: use Mk's order predicates directly. The capacity query compares
// requested limits with the current task's budget without creating workers.

import std.atomic
import std.runtime

ParseOrder(s: str): Invalid!atomic.Order {
    match s {
        "unordered" { return atomic.Unordered }
        "relaxed" { return atomic.Relaxed }
        "acquire" { return atomic.Acquire }
        "release" { return atomic.Release }
        "acqrel" { return atomic.AcqRel }
        "seqcst" { return atomic.SeqCst }
        _ { fail Invalid }
    }
}

Order(sys: &System): Problem!void {
    if sys.args.Len() != 3 {
        fail Invalid
    }
    order := try ParseOrder(sys.args[2])
    try sys.Print(
        "load {load} store {store} modify {modify} fence {fence}\n",
        (
            load: order.CanLoad(),
            store: order.CanStore(),
            modify: order.CanModify(),
            fence: order.CanFence(),
        ),
    )
}

Capacity(sys: &System): Problem!void {
    if sys.args.Len() != 5 {
        fail Invalid
    }
    tasks := try Number(sys.args[2])
    bytes := try Number(sys.args[3])
    registers := try Number(sys.args[4])
    if tasks == 0 {
        fail Invalid
    }
    cpus := runtime.Processors()
    workers := runtime.Carriers()
    bounds := runtime.StackBounds()
    remaining := runtime.StackRemaining()
    if cpus < 1 || workers < 1 || bounds.hi < bounds.lo || remaining > bounds.hi - bounds.lo {
        fail Disagree
    }
    parallel := tasks <= Cast[u64](cpus) && tasks <= Cast[u64](workers)
    stack := bytes <= u64(remaining)
    fits := registers <= Cast[u64](runtime.RegCount())
    try sys.Print("parallel {parallel} stack {stack} registers {fits}\n", (parallel, stack, fits))
}
