// Why: identical workloads should give identical hit rates and wire data.
// What: a plan language for invalidation, time, capacity and HTTP requests.
// How: immutable plan data in the parent arena and one arena reset after
// each transfer. Neither the clock nor the network can change the output.

const MaxLimit = MaxBody * CacheSlots

struct Words {
    first: str
    rest: str
}

Take(text: str): Words from text {
    if pair := text.SplitOnce(" ") {
        return Words(first: pair.before, rest: pair.after.Trim())
    }
    return Words(first: text, rest: "")
}

error InvalidStep
error Capacity
error ReportFailed
error OverBudget
type PlanError = BadTarget | InvalidStep | Capacity | ReportFailed | OverBudget | BrokenWire

Replay(sys: &System, text: str): int {
    var scratch := Arena.New(sys.heap) else {
        return Refuse(sys, "cannot prepare replay")
    }
    defer scratch.Free()
    var state := Store.New()
    var n := 0
    for raw in text.Lines() {
        n += 1
        if n > MaxLines {
            return Refuse(sys, "too many lines")
        }
        line := raw.Trim()
        if line == "" || line.StartsWith("#") {
            continue
        }
        Step(sys, mut scratch, mut state, line) else e {
            why := match e {
                BadTarget { "invalid HTTPS address" }
                InvalidStep { "invalid command" }
                Capacity { "catalog full" }
                ReportFailed { "report failed" }
                OverBudget { "request limit exceeded" }
                BrokenWire { "HTTP round trip failed" }
            }
            sys.PrintErr("edgecache: line {n}: {why}\n", (n, why)) else {}
            return 1
        }
        _ = state.Audit()
    }
    return Report(sys, &state)
}

Report(sys: &System, state: &Store): int {
    s := state.stats
    count := state.Audit()
    sys.Print("requests={requests} hits={hits} misses={misses} validated={validations} bypassed={bypasses}\n", (requests: s.requests, hits: s.hits, misses: s.misses, validations: s.validations, bypasses: s.bypasses)) else { return 1 }
    sys.Print("resident={count} bytes={used} evicted={evictions} expired={expired} sent={transfers}\n", (count, used: state.used, evictions: s.evictions, expired: s.expired, transfers: s.transfers)) else { return 1 }
    return 0
}

Step(sys: &System into state, scratch: mut Arena, state: mut Store, line: str): PlanError!void {
    cmd := Take(line)
    arg := cmd.rest
    match cmd.first {
        "PUBLISH" {
            try Publish(sys.arena, state, arg)
        }
        "LIMIT" {
            bytes := Number(arg, MaxLimit) else { fail InvalidStep }
            state.Resize(bytes)
        }
        "ADVANCE" {
            seconds := Number(arg, MaxLifetime) else { fail InvalidStep }
            state.Advance(seconds)
        }
        "CLEAR" {
            if arg != "" {
                fail InvalidStep
            }
            state.Flush()
        }
        "PURGE" {
            target := try Address.Parse(sys.arena, arg)
            state.Purge(target.key)
        }
        "REVOKE" {
            target := try Address.Parse(sys.arena, arg)
            if !state.Revoke(target.key) {
                fail InvalidStep
            }
        }
        "REPORT" {
            if arg != "" {
                fail InvalidStep
            }
            if Report(sys, &*state) != 0 {
                fail ReportFailed
            }
        }
        _ {
            try Requests(sys, scratch, state, cmd)
        }
    }
}

Publish(a: &Arena into state, state: mut Store, args: str): PlanError!void {
    target := Take(args)
    age := Take(target.rest)
    access := Take(age.rest)
    life := Number(age.first, MaxLifetime) else { fail InvalidStep }
    if access.first != "public" && access.first != "private" {
        fail InvalidStep
    }
    body := access.rest
    if body.Len() > MaxBody {
        fail InvalidStep
    }
    address := try Address.Parse(a, target.first)
    asset := Asset(
        key: address.key,
        body: a.Dup(body) else { fail Capacity },
        revision: 0,
        lifetime: life,
        private: access.first == "private",
    )
    if !state.Publish(asset) {
        fail Capacity
    }
}

struct Batch {
    intent: Intent
    count: int
    target: str
}

Batch.Parse(cmd: Words): InvalidStep!Batch from cmd {
    var count := 1
    var target := cmd.rest
    var intent := Ordinary
    match cmd.first {
        "GET" {}
        "AUTH" { intent.authorized = true }
        "REFRESH" { intent.refresh = true }
        "IF" {
            pair := Take(cmd.rest)
            intent.validator = Number(pair.first, MaxLines) else { fail InvalidStep }
            if intent.validator == 0 {
                fail InvalidStep
            }
            target = pair.rest
        }
        "REPEAT" {
            pair := Take(cmd.rest)
            count = Number(pair.first, MaxRequests) else { fail InvalidStep }
            if count == 0 {
                fail InvalidStep
            }
            target = pair.rest
        }
        _ { fail InvalidStep }
    }
    return Batch(intent: intent, count: count, target: target)
}

Requests(sys: &System, scratch: mut Arena, state: mut Store, cmd: Words): PlanError!void {
    batch := try Batch.Parse(cmd)
    if batch.count > MaxRequests - state.stats.requests {
        fail OverBudget
    }
    address := try Address.Parse(sys.arena, batch.target)
    for _ in 0..batch.count {
        sent := try Exchange(sys, &*scratch, state, &address, batch.intent, batch.count == 1)
        state.stats.transfers += sent
        scratch.Reset()
    }
}

Exchange(sys: &System, a: &Arena, state: mut Store, target: &Address, want: Intent, detail: bool): PlanError!int {
    incoming := try target.Incoming(a, sys.io, want)
    reply := state.Request(target.key, incoming.refresh, incoming.authorized)
    msg := reply.Outgoing(a, incoming) else { fail BrokenWire }
    wire := msg.Emit(a, sys.io) else { fail BrokenWire }
    bytes := try msg.Check(a, wire)
    if detail {
        rev := reply.asset.revision
        sys.Print("{result} {status} v{rev} ttl={remaining} bytes={bytes}\n", (result: reply.result, status: msg.status, rev, remaining: reply.remaining, bytes)) else { fail ReportFailed }
    }
    return bytes
}
