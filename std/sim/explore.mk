// Why: repeated seeds alone cannot deliberately try a different runnable task.
// What: bounded overrides for mk test and a record of the choices it can vary.
// How: choice zero follows Best. Higher choices enumerate the remaining ready
// tasks in registry order. A single ready task consumes no choice.

import std.rt

struct SchedulePlan {
    depth: int
    next: int
    picks: [64]int
    faults: u64
    crashes: u64
    tasks: u64
    skipped: u64
    injection: int
}

ReadSchedule(): SchedulePlan {
    var plan := SchedulePlan(depth: 0, next: 0, picks: [0; 64], faults: 0, crashes: 0, tasks: 0, skipped: 0, injection: 0)
    spec := rt.Env("MK_SIM_PLAN") else {
        return plan
    }
    token := rt.Env("MK_TESTING_EXPECT") else {
        return plan
    }
    if token.Len() > 64 {
        return plan
    }
    var i := -1
    for part in spec.Split(",") {
        var n := 0
        for b in part.AsBytes() {
            if b < 48 || b > 57 || n > 1000000 {
                return plan
            }
            n = n * 10 + int(b) - 48
        }
        if i < 0 {
            if n > plan.picks.Len() {
                return plan
            }
            plan.depth = n
        } else if i < plan.depth {
            plan.picks[i] = n
        } else if n < 64 {
            plan.skipped = plan.skipped | (u64(1) << Cast[u32](n))
        }
        i += 1
    }
    ReportChoice(token, 0, 0)
    return plan
}

ReportChoice(token: str, depth: int, count: int) {
    var buf: [128]u8 = [0; 128]
    var at := rt.Put(mut buf[..], 0, "MK_CHOICE ")
    at = rt.Put(mut buf[..], at, token)
    at = rt.Put(mut buf[..], at, " ")
    at = rt.Digits(mut buf[..], at, Cast[u64](depth))
    at = rt.Put(mut buf[..], at, " ")
    at = rt.Digits(mut buf[..], at, Cast[u64](count))
    at = rt.Put(mut buf[..], at, "\n")
    rt.WriteErr(buf[..at])
}

// Every eligible injection consumes an ordinal even when replay omits it.
SchedulePlan.Inject(mut self): bool {
    if self.depth == 0 || self.injection >= 64 {
        return true
    }
    i := self.injection
    self.injection += 1
    token := rt.Env("MK_TESTING_EXPECT") else {
        return true
    }
    ReportChoice(token, 64, self.injection)
    return (self.skipped & (u64(1) << Cast[u32](i))) == 0
}

// Report once per freed world. A missing report is incomplete coverage.
ReportParticipation(w: &World) {
    if w.choices.depth == 0 {
        return
    }
    token := rt.Env("MK_TESTING_EXPECT") else {
        return
    }
    var buf: [256]u8 = [0; 256]
    var at := rt.Put(mut buf[..], 0, "MK_PARTICIPATION ")
    at = rt.Put(mut buf[..], at, token)
    for n in [w.ops, w.choices.faults, w.choices.crashes, u64(w.epoch - 1), w.choices.tasks] {
        at = rt.Put(mut buf[..], at, " ")
        at = rt.Digits(mut buf[..], at, n)
    }
    at = rt.Put(mut buf[..], at, "\n")
    rt.WriteErr(buf[..at])
}

ScheduleChoice(w: mut World): int {
    best := Best(&*w)
    if best < 0 || w.choices.next >= w.choices.depth {
        return best
    }
    var count := 1
    var chosen := best
    k := w.choices.next
    for i in 0..w.tasks.Len() {
        if i != best && w.tasks.Get(i).state == TReady {
            if w.choices.picks[k] == count {
                chosen = i
            }
            count += 1
        }
    }
    if count > 1 {
        w.choices.next += 1
        token := rt.Env("MK_TESTING_EXPECT") else {
            return best
        }
        ReportChoice(token, k, count)
    }
    return chosen
}

test "a registry reservation can be abandoned and the same slot reused" {
    first := ReserveSlot() else {
        Panic("missing registry slot")
    }
    i := first.slot
    first.Abort()
    second := ReserveSlot() else {
        Panic("slot leaked")
    }
    Assert(second.slot == i)
    second.Abort()
}

test "a failed publication retains its owner and a stale ticket cannot lock a reused slot" {
    first := ReserveSlot() else {
        Panic("missing registry slot")
    }
    idx := first.slot
    token := NewToken()
    stale := SlotTicket(slot: idx, generation: token)
    _ = first.Publish(token, 0, false) else {
        first.Abort()
        next := ReserveSlot() else {
            Panic("slot leaked after failed publication")
        }
        Assert(next.slot == idx)
        next.Abort()
        Assert(!stale.Lock(false))
        return
    }
    Panic("published an empty slot")
}
