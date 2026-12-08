// Why: concurrent trace recording and replay must identify each task
// deterministically without OS thread IDs or pointer addresses, and must bind
// explicit TagTask labels cleanly even when multiple tasks share a label or
// enter out of spawn order across parallel carriers.
//
// What: TagTask and the logical task-key helpers (DeriveTaskKey, TaggedTaskKey,
// NextUniqueTagKey, IsKeyBound, BindTaggedTaskForOp, BindTaggedTaskForDeadline,
// BindTaggedTaskOnExit, FindTaskRec, EnsureTaskRec, RegisterBornTask,
// RecordTaskEnd).
//
// How: direct children of Root receive sequential keys (2, 3, ...), deeper
// descendants derive hierarchical FNV-1a keys on the spawner's stack via
// HookBorn, and TagTask hashes labels into the top 48 bits of the tagged domain
// with a 16-bit per-label occurrence ordinal. On replay, tagged tasks bind
// lazily on their first I/O op, deadline arm, or task exit against unbound keys
// in their label group so multi-carrier arrival races never mismatch digests.

import std.core

// DeriveTaskKey computes the deterministic logical key of parent_key's
// child_seq-th child (1-based). Root's direct children get 2, 3, ...; deeper
// descendants get a deterministic FNV hash in the DerivedKeyMask domain.
DeriveTaskKey(parent_key: u64, child_seq: u64): u64 {
    if parent_key == RootTaskKey {
        return RootTaskKey + child_seq
    }
    h := FnvU64(FnvU64(TaskKeySeed, parent_key), child_seq)
    return DerivedKeyMask | (h & KeyPayloadMask)
}

// TaggedTaskKey hashes an explicit label into the top 48 bits of the
// TaggedKeyMask domain; the low 16 bits hold the per-label occurrence ordinal.
TaggedTaskKey(label: str): u64 {
    h := FnvBytes(TagKeySeed, label.AsBytes()) & TaggedGroupHashMask
    return TaggedKeyMask | (h << TaggedGroupShift)
}

// NextUniqueTagKey assigns a unique logical key in base's label group using a
// monotonic per-label occurrence ordinal in the low 16 bits.
NextUniqueTagKey(t: &Tape, rt_id: u64, base: u64): u64 {
    var occ: u64 = 0
    for i in 0..t.task_map.Len() {
        rec := t.task_map.Get(i)
        if rec.rt_id != rt_id && rec.tag_base == base {
            occ += 1
        }
    }
    return base | (occ & TaggedOccMask)
}

// IsKeyBound reports whether another task in t.task_map has already bound key.
IsKeyBound(t: &Tape, key: u64, self_ti: int): bool {
    for i in 0..t.task_map.Len() {
        if i != self_ti {
            rec := t.task_map.Get(i)
            if rec.tag_bound && rec.key == key {
                return true
            }
        }
    }
    return false
}

// BindTaggedTaskForOp binds an unbound tagged replay task in base's label group
// to the first unbound recorded task_key whose first unconsumed I/O event
// matches (op, full_digest) and fits in max_out.
BindTaggedTaskForOp(t: mut Tape, ti: int, op: u8, full_digest: u64, max_out: int): u64 {
    base := t.task_map.Get(ti).tag_base
    for i in 0..t.events.Len() {
        ev := t.events.Get(i)
        if ev.consumed || ev.op == OFire || ev.op == OTaskEnd {
            continue
        }
        if (ev.task_key & TaggedGroupMask) != base || IsKeyBound(&*t, ev.task_key, ti) {
            continue
        }
        if FindNextTaskEvent(&*t, ev.task_key) != i {
            continue
        }
        if ev.op == op && ev.digest == full_digest && ev.n <= max_out {
            rec := t.task_map.Mut(ti)
            rec.key = ev.task_key
            rec.tag_bound = true
            return ev.task_key
        }
    }
    return 0
}

// BindTaggedTaskForDeadline binds an unbound tagged replay task whose first I/O
// op is ODeadline by matching nanos and arm sequence 1 against unbound keys in
// its label group.
BindTaggedTaskForDeadline(t: mut Tape, ti: int, nanos: i64): u64 {
    base := t.task_map.Get(ti).tag_base
    for i in 0..t.events.Len() {
        ev := t.events.Get(i)
        if ev.consumed || ev.op != ODeadline {
            continue
        }
        if (ev.task_key & TaggedGroupMask) != base || IsKeyBound(&*t, ev.task_key, ti) {
            continue
        }
        if FindNextTaskEvent(&*t, ev.task_key) != i {
            continue
        }
        cand_num := FnvU64(FnvU64(ArmKeySeed, ev.task_key), 1)
        cand_d := FnvU64(FnvU64(FnvI(FnvSeed, nanos), cand_num), 0)
        if ev.digest == cand_d {
            rec := t.task_map.Mut(ti)
            rec.key = ev.task_key
            rec.tag_bound = true
            rec.arm_seq = 1
            return cand_num
        }
    }
    return NextTaskArmNum(t)
}

// BindTaggedTaskOnExit binds an unbound tagged replay task that exited with no
// I/O calls to an unbound recorded task_key in its label group that holds only
// an OTaskEnd marker.
BindTaggedTaskOnExit(t: mut Tape, ti: int) {
    base := t.task_map.Get(ti).tag_base
    for i in 0..t.events.Len() {
        ev := t.events.Get(i)
        if ev.consumed || ev.op != OTaskEnd {
            continue
        }
        if (ev.task_key & TaggedGroupMask) != base || IsKeyBound(&*t, ev.task_key, ti) {
            continue
        }
        if FindNextTaskEvent(&*t, ev.task_key) < 0 {
            rec := t.task_map.Mut(ti)
            rec.key = ev.task_key
            rec.tag_bound = true
            return
        }
    }
}

// FindTaskRec returns the index of runtime task rt_id in t.task_map, or -1.
FindTaskRec(t: &Tape, rt_id: u64): int {
    for i in 0..t.task_map.Len() {
        if t.task_map.Get(i).rt_id == rt_id {
            return i
        }
    }
    return -1
}

// EnsureTaskRec looks up or registers rt_id in t.task_map under the tape lock.
// Main (rt_id <= 1) maps to RootTaskKey; any other unregistered task gets a
// deterministic external fallback key.
EnsureTaskRec(t: mut Tape, rt_id: u64): int {
    i := FindTaskRec(&*t, rt_id)
    if i >= 0 {
        return i
    }
    var key: u64 = RootTaskKey
    if rt_id > 1 {
        t.ext_task_seq += 1
        key = ExternalKeyBase + t.ext_task_seq
    }
    if !t.task_map.Push(TaskRec(rt_id: rt_id, key: key, tag_base: 0, tag_bound: true, child_seq: 0, arm_seq: 0,
        last_op_id: 0, exited: false, waiting: false, wait_idx: -1)) {
        t.diverged = true
        return -1
    }
    return t.task_map.Len() - 1
}

// RegisterBornTask records a newly spawned task's deterministic logical key on
// the spawner's stack (HookBorn), before the child can run.
RegisterBornTask(t: mut Tape, child_rt_id: u64) {
    sp_id := CurrentRuntimeTaskId()
    si := EnsureTaskRec(t, sp_id)
    var parent_key: u64 = RootTaskKey
    var parent_op: u64 = 0
    var child_seq: u64 = 1
    if si >= 0 {
        sp := t.task_map.Mut(si)
        sp.child_seq += 1
        parent_key = sp.key
        parent_op = sp.last_op_id
        child_seq = sp.child_seq
    }
    child_key := DeriveTaskKey(parent_key, child_seq)
    ci := FindTaskRec(&*t, child_rt_id)
    if ci >= 0 {
        rec := t.task_map.Mut(ci)
        rec.key = child_key
        rec.tag_base = 0
        rec.tag_bound = true
        rec.child_seq = 0
        rec.arm_seq = 0
        rec.last_op_id = parent_op
        rec.exited = false
        rec.waiting = false
        rec.wait_idx = -1
        return
    }
    if !t.task_map.Push(TaskRec(rt_id: child_rt_id, key: child_key, tag_base: 0, tag_bound: true, child_seq: 0,
        arm_seq: 0, last_op_id: parent_op, exited: false, waiting: false, wait_idx: -1)) {
        t.diverged = true
    }
}

// RecordTaskEnd runs on HookLast (LastBit) under the tape lock. A concurrent
// Recorder appends an OTaskEnd marker; a concurrent Replayer marks the task
// exited, advances any ready OTaskEnd events and wakes barrier waiters.
RecordTaskEnd(t: mut Tape, slot: int, ended_rt_id: u64) {
    ti := FindTaskRec(&*t, ended_rt_id)
    if ti < 0 {
        return
    }
    if t.replay && !t.task_map.Get(ti).tag_bound && t.task_map.Get(ti).tag_base != 0 {
        BindTaggedTaskOnExit(t, ti)
    }
    key := t.task_map.Get(ti).key
    last_op := t.task_map.Get(ti).last_op_id
    t.task_map.Mut(ti).exited = true
    t.task_map.Mut(ti).waiting = false
    t.task_map.Mut(ti).wait_idx = -1
    if !t.replay {
        if !t.freed {
            var empty: [0]u8 = [0; 0]
            t.next_complete_seq += 1
            AppendConcurrent(t, OTaskEnd, TaskEndDigest, 0, core.SysErr.None, 0, 0, key, last_op, 0,
                t.next_complete_seq, &empty, &empty)
        }
        return
    }
    AdvanceInstantEvents(t, slot)
    WakeBarrier(slot)
}

/// Binds the calling task to a deterministic logical task key derived from
/// label on a Recorder or Replayer Io. Call before the task's I/O operations
/// when tasks may enter in nondeterministic order. No-op on any other Io.
/// O(tasks); allocates at most one entry on the tape's heap.
export TagTask(io: Io, label: str) {
    e := EnterTape(io)
    if !e.ok {
        return
    }
    t := TapeOf(&e)
    if t.concurrent {
        rt_id := CurrentRuntimeTaskId()
        base := TaggedTaskKey(label)
        ti := FindTaskRec(&*t, rt_id)
        if ti >= 0 && t.task_map.Get(ti).tag_base == base {
            UnlockSlot(e.slot)
            return
        }
        key := NextUniqueTagKey(&*t, rt_id, base)
        bound := !t.replay
        if ti >= 0 {
            rec := t.task_map.Mut(ti)
            rec.key = key
            rec.tag_base = base
            rec.tag_bound = bound
            rec.child_seq = 0
            rec.arm_seq = 0
        } else {
            if !t.task_map.Push(TaskRec(rt_id: rt_id, key: key, tag_base: base, tag_bound: bound, child_seq: 0,
                arm_seq: 0, last_op_id: 0, exited: false, waiting: false, wait_idx: -1)) {
                t.diverged = true
            }
        }
    }
    UnlockSlot(e.slot)
}
