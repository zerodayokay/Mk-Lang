// Why: repeated seeds alone cannot deliberately try a different runnable task.
// What: bounded overrides for mk test and a record of the choices it can vary.
// How: choice zero follows Best. Higher choices enumerate the remaining ready
// tasks in registry order. A single ready task consumes no choice.

import std.rt

struct SchedulePlan {
    depth: int
    next: int
    picks: [64]int
}

ReadSchedule(): SchedulePlan {
    var plan := SchedulePlan(depth: 0, next: 0, picks: [0; 64])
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
