// Why: a concurrent run whose tasks overlap their Io calls completes them
// out of start order, so a replay that pops one global FIFO queue diverges
// whenever two tasks race.
//
// What: RecordOptions, DefaultRecordOptions, ReplayOptions, DefaultReplayOptions,
// OpEvent, ReplayDiverged, TagTask, Recorder.NewWith, Replayer.NewWith,
// Replayer.WithOrderedReplay, Replayer.Check, Replayer.Events, and the
// versioned concurrent trace encoder, parser, task-key registry and
// completion-sequence barrier.
//
// How: each recorded op gets a monotonic op_id and start_seq at entry, a
// deterministic logical task_key derived from spawn hierarchy (or TagTask)
// rather than OS thread IDs or pointer addresses, a causal parent_op_id, and
// a monotonic complete_seq at completion. On replay, each task matches its
// own recorded events in per-task order and suspends on a static slot word
// until complete_seq reaches its event, failing fast with ReplayDiverged
// when a diverged program cannot make progress.

import std.core
import std.raw
import std.rt
import std.task
import std.time

// Versioned concurrent trace header: leading byte 0x3F lies strictly between
// legacy op 36 (OTryRecvFrom) and OCall (64), so no legacy log starts with it.
const ConcurrentMagicLen: int = 8
const ConcurrentMagic: [8]u8 = [0x3F, 0x4D, 0x4B, 0x54, 0x52, 0x43, 0x02, 0x00]

// ConcurrentHeader is RecordHeader (41) plus five 8-byte sequence/identity
// fields: op_id, task_key, parent_op_id, start_seq and complete_seq.
const ConcurrentHeader: int = 81
const OffOpId: int = 41
const OffTaskKey: int = 49
const OffParentOpId: int = 57
const OffStartSeq: int = 65
const OffCompleteSeq: int = 73

// OTaskEnd marks a task's return (HookLast) in a concurrent trace so replay
// preserves happens-before between a finishing task and a later completion.
const OTaskEnd: u8 = 37
const TaskEndDigest: u64 = 0x7A5C_E4D0_1B2C_3D4E

// Logical task key domains: bit 63 for explicit TagTask labels, bit 62 for
// hierarchical derived keys, and small integers (1 for root, 2.. for root's
// direct children) below both masks.
const RootTaskKey: u64 = 1
const DerivedKeyMask: u64 = 0x4000_0000_0000_0000
const TaggedKeyMask: u64 = 0x8000_0000_0000_0000
const KeyPayloadMask: u64 = 0x3FFF_FFFF_FFFF_FFFF
const TaggedGroupShift: u64 = 16
const TaggedGroupHashMask: u64 = 0x0000_3FFF_FFFF_FFFF
const TaggedGroupMask: u64 = 0xFFFF_FFFF_FFFF_0000
const TaggedOccMask: u64 = 0x0000_0000_0000_FFFF
const TaskKeySeed: u64 = 0x5441_534B_4B45_5901
const TagKeySeed: u64 = 0x5441_474B_4559_0002
const ArmKeySeed: u64 = 0x4152_4D4B_4559_0003
const ExternalKeyBase: u64 = 0x2000_0000_0000_0000

// DefaultBarrierTimeoutNs bounds how long a concurrent replay task waits at
// the completion barrier with zero forward progress before declaring divergence.
const DefaultBarrierTimeoutNs: i64 = 500_000_000

// Shift and bitmask constants for decoding runtime task IDs and record sizes.
const PayloadLenMask: u64 = 0xFFFF_FFFF

/// A concurrent or sequential replay diverged from its recorded trace, or
/// stalled past the completion barrier timeout.
export error ReplayDiverged

/// Options for Recorder.NewWith. Start from DefaultRecordOptions.
export struct RecordOptions {
    /// Record logical task identity, operation start sequence and completion
    /// sequence so overlapping concurrent operations replay in exact recorded
    /// completion order.
    export ordered_concurrent: bool
    sealed: u8
}

/// Legacy single-stream recording, matching Recorder.New.
export const DefaultRecordOptions: RecordOptions = RecordOptions(
    ordered_concurrent: false,
    sealed: 0,
)

/// Options for Replayer.NewWith. Start from DefaultReplayOptions.
export struct ReplayOptions {
    /// Enforce completion-sequence ordering across concurrent tasks when
    /// replaying a concurrent trace.
    export ordered_concurrent: bool
    /// Maximum wall-clock wait at the completion barrier with zero forward
    /// progress before marking the replay diverged.
    export barrier_timeout: time.Duration
    sealed: u8
}

/// Ordered concurrent replay with a 500 ms stalled-barrier timeout.
export const DefaultReplayOptions: ReplayOptions = ReplayOptions(
    ordered_concurrent: true,
    barrier_timeout: core.DurationOf(DefaultBarrierTimeoutNs),
    sealed: 0,
)

/// Metadata of one recorded I/O operation in a concurrent trace.
export struct OpEvent {
    /// Record op tag byte.
    export op: u8
    /// Monotonic unique operation ID assigned at operation start.
    export op_id: u64
    /// Deterministic logical task identity.
    export task_key: u64
    /// Causal parent operation ID, or 0 for a root operation.
    export parent_op_id: u64
    /// Global monotonic sequence when the operation entered the recorder.
    export start_seq: u64
    /// Global monotonic sequence when the operation completed.
    export complete_seq: u64
    /// Length in bytes of the operation's recorded output payload.
    export payload_len: int
}

// TaskRec tracks one runtime task's deterministic logical identity and replay
// state inside a Tape.
struct TaskRec {
    rt_id: u64
    key: u64
    tag_base: u64
    tag_bound: bool
    child_seq: u64
    arm_seq: u64
    last_op_id: u64
    exited: bool
    waiting: bool
    wait_idx: int
}

// EventRec is the parsed index entry of one record in a concurrent trace.
struct EventRec {
    offset: int
    op: u8
    digest: u64
    value: i64
    errw: u32
    os: i64
    n: int
    op_id: u64
    task_key: u64
    parent_op_id: u64
    start_seq: u64
    complete_seq: u64
    consumed: bool
}

// Static per-slot barrier words so tasks woken after Replayer.Free never touch
// freed Tape memory (matching MainWords in sched.mk).
var BarrierWords: ParkSet = ParkSet(w: [0; 64])

BarrierWord(slot: int): *u32 {
    unsafe "BarrierWords is static and never freed" {
        return raw.Of(&BarrierWords.w[slot])
    }
}

BarrierAtomic(slot: int): &raw.Atomic[u32] {
    unsafe "a u32 in static memory has raw.Atomic[u32]'s layout" {
        return &*raw.PtrCast[u32, raw.Atomic[u32]](BarrierWord(slot))
    }
}

WakeBarrier(slot: int) {
    _ = BarrierAtomic(slot).Add(1)
    if rt.UsesTasks() {
        task.WakeWord(BarrierWord(slot), true)
    }
}

// CurrentRuntimeTaskId returns the running task's monotonic runtime id (1 for
// Main, 2.. for spawned tasks, 0 off a task stack). Used only as a local lookup
// key into Tape.task_map, never written into logs.
CurrentRuntimeTaskId(): u64 {
    h := rt.CurrentSlot()
    if raw.IsNull(h) {
        return 0
    }
    unsafe "h is the running task's own live SlotHeader" {
        return (*h).id
    }
}

// IsConcurrentLog reports whether log starts with the versioned concurrent
// trace header.
IsConcurrentLog(log: []u8): bool {
    if log.Len() < ConcurrentMagicLen {
        return false
    }
    for i in 0..ConcurrentMagicLen {
        if log[i] != ConcurrentMagic[i] {
            return false
        }
    }
    return true
}

// BeginConcurrentOp assigns op_id and start_seq at operation entry under the
// tape lock and returns the calling task's logical task_key and parent_op_id.
BeginConcurrentOp(t: mut Tape): (op_id: u64, task_key: u64, parent_op_id: u64, start_seq: u64) {
    rt_id := CurrentRuntimeTaskId()
    ti := EnsureTaskRec(t, rt_id)
    var key: u64 = RootTaskKey
    var parent: u64 = 0
    if ti >= 0 {
        rec := t.task_map.Get(ti)
        key = rec.key
        parent = rec.last_op_id
    }
    t.next_op_id += 1
    t.next_start_seq += 1
    return (op_id: t.next_op_id, task_key: key, parent_op_id: parent, start_seq: t.next_start_seq)
}

// NextTaskArmNum returns a per-task deterministic deadline arm number in
// concurrent mode so two tasks arming deadlines concurrently never swap IDs.
NextTaskArmNum(t: mut Tape): u64 {
    rt_id := CurrentRuntimeTaskId()
    ti := EnsureTaskRec(t, rt_id)
    var key: u64 = RootTaskKey
    var seq: u64 = 1
    if ti >= 0 {
        rec := t.task_map.Mut(ti)
        rec.arm_seq += 1
        key = rec.key
        seq = rec.arm_seq
    }
    return FnvU64(FnvU64(ArmKeySeed, key), seq)
}

// UpdateTaskLastOp records op_id as the calling task's latest causal op.
UpdateTaskLastOp(t: mut Tape, op_id: u64) {
    if op_id == 0 {
        return
    }
    rt_id := CurrentRuntimeTaskId()
    ti := FindTaskRec(&t, rt_id)
    if ti >= 0 {
        t.task_map.Mut(ti).last_op_id = op_id
    }
}

// AppendConcurrent writes one v2 concurrent trace record under the tape lock.
AppendConcurrent(
    t: mut Tape,
    op: u8,
    dg: u64,
    value: i64,
    err: core.SysErr,
    os: i64,
    op_id: u64,
    task_key: u64,
    parent_op_id: u64,
    start_seq: u64,
    complete_seq: u64,
    a: []u8,
    b: []u8,
) {
    if t.diverged {
        return
    }
    n := a.Len() + b.Len()
    if !t.log.Reserve(t.log.Len() + ConcurrentHeader + n) {
        t.diverged = true
        return
    }
    var hdr: [81]u8 = [0; 81]
    hdr[0] = op
    PutAt(mut hdr, 1, dg)
    PutAt(mut hdr, 9, Trunc[u64](value))
    PutAt(mut hdr, 17, u64(u32(err)))
    PutAt(mut hdr, 25, Trunc[u64](os))
    PutAt(mut hdr, 33, Cast[u64](n))
    PutAt(mut hdr, OffOpId, op_id)
    PutAt(mut hdr, OffTaskKey, task_key)
    PutAt(mut hdr, OffParentOpId, parent_op_id)
    PutAt(mut hdr, OffStartSeq, start_seq)
    PutAt(mut hdr, OffCompleteSeq, complete_seq)
    _ = AppendBytes(mut t.log, &hdr)
    _ = AppendBytes(mut t.log, a)
    _ = AppendBytes(mut t.log, b)
}

// ParseConcurrentLog indexes every v2 record in t.log into t.events. Returns
// false on OOM; sets t.diverged on a truncated or malformed log.
ParseConcurrentLog(t: mut Tape): bool {
    b := t.log.View()
    if !IsConcurrentLog(b) {
        t.diverged = true
        return true
    }
    var at := ConcurrentMagicLen
    var prev_cseq: u64 = 0
    for at < b.Len() {
        if at + ConcurrentHeader > b.Len() {
            t.diverged = true
            return true
        }
        op := b[at]
        dg := GetU64(b, at + 1)
        val := Trunc[i64](GetU64(b, at + 9))
        errw := Trunc[u32](GetU64(b, at + 17))
        os := Trunc[i64](GetU64(b, at + 25))
        raw_n := GetU64(b, at + 33)
        if raw_n > PayloadLenMask {
            t.diverged = true
            return true
        }
        n := Cast[int](raw_n)
        if at + ConcurrentHeader + n > b.Len() {
            t.diverged = true
            return true
        }
        op_id := GetU64(b, at + OffOpId)
        tkey := GetU64(b, at + OffTaskKey)
        pop := GetU64(b, at + OffParentOpId)
        sseq := GetU64(b, at + OffStartSeq)
        cseq := GetU64(b, at + OffCompleteSeq)
        if cseq <= prev_cseq {
            t.diverged = true
            return true
        }
        prev_cseq = cseq
        if !t.events.Push(EventRec(offset: at, op, digest: dg, value: val, errw, os, n, op_id,
            task_key: tkey, parent_op_id: pop, start_seq: sseq, complete_seq: cseq, consumed: false)) {
            return false
        }
        at = at + ConcurrentHeader + n
    }
    t.pos = b.Len()
    return true
}

// TaskHasExited reports whether the task owning key has already ended.
TaskHasExited(t: &Tape, key: u64): bool {
    var saw_exited := false
    for i in 0..t.task_map.Len() {
        rec := t.task_map.Get(i)
        if rec.tag_bound && rec.key == key {
            if !rec.exited {
                return false
            }
            saw_exited = true
        }
    }
    return saw_exited
}

// TaskIsWaitingElsewhere reports whether every known task with key is already
// parked at the barrier for an event strictly after t.next_idx.
TaskIsWaitingElsewhere(t: &Tape, key: u64): bool {
    var saw := false
    for i in 0..t.task_map.Len() {
        rec := t.task_map.Get(i)
        if rec.tag_bound && rec.key == key && !rec.exited {
            if !rec.waiting || rec.wait_idx <= t.next_idx {
                return false
            }
            saw = true
        }
    }
    return saw
}

// AdvanceInstantEvents advances t.next_idx across already-consumed events,
// due OFire records and OTaskEnd markers whose tasks have already exited.
AdvanceInstantEvents(t: mut Tape, slot: int) {
    _ = slot
    for !t.diverged && t.next_idx < t.events.Len() {
        ev := t.events.Get(t.next_idx)
        if ev.consumed {
            t.next_idx += 1
            continue
        }
        if ev.op == OTaskEnd {
            if TaskHasExited(&t, ev.task_key) {
                t.events.Mut(t.next_idx).consumed = true
                t.next_idx += 1
                continue
            }
            return
        }
        if ev.op == OFire {
            num := Trunc[u64](ev.value)
            di := FindNum(&t, num)
            if ev.digest != FireDigest || ev.n != 0 || ev.os < 0 || ev.os > 1 || di < 0 || t.dls.Get(di).fired {
                t.diverged = true
                return
            }
            t.events.Mut(t.next_idx).consumed = true
            t.next_idx += 1
            x := t.dls.Get(di)
            t.dls.Set(di, DlRec(rec: x.rec, num: x.num, at: x.at, fired: true, arming: false))
            var won := false
            unsafe "a listed scope record is live until its Join removes it under the slot lock" {
                task.DeadlineFireRec(raw.FromAddr[u8](x.rec))
                won = task.DeadlineExpired(raw.FromAddr[u8](x.rec))
            }
            if !won {
                t.diverged = true
                return
            }
            continue
        }
        return
    }
}

// CannotEverComplete detects deterministic barrier deadlocks without waiting
// for barrier_timeout.
CannotEverComplete(t: &Tape, need: EventRec, my_key: u64): bool {
    if !rt.UsesTasks() {
        return true
    }
    if need.op == OFire {
        return true
    }
    if need.task_key == my_key {
        return true
    }
    is_tagged := (need.task_key & TaggedKeyMask) != 0
    // Every task key (including disambiguated TagTask keys) is unique for the
    // tape's lifetime and can never be assigned to a second task once exited.
    if need.op != OTaskEnd && TaskHasExited(&t, need.task_key) {
        return true
    }
    if TaskIsWaitingElsewhere(&t, need.task_key) {
        return true
    }
    // Only apply closed-world task counts when every task belongs to this tape's
    // scope hierarchy (no external untagged or tagged tasks outside HookBorn).
    if t.ext_task_seq == 0 && !is_tagged {
        if t.tasks <= 0 && my_key == RootTaskKey && need.task_key != RootTaskKey {
            return true
        }
        if t.tasks > 0 && t.waiters >= t.tasks {
            return true
        }
    }
    return false
}

// FindNextTaskEvent finds the first unconsumed I/O event belonging to key.
FindNextTaskEvent(t: &Tape, key: u64): int {
    start := if t.ordered { t.next_idx } else { 0 }
    for i in start..t.events.Len() {
        ev := t.events.Get(i)
        if !ev.consumed && ev.op != OFire && ev.op != OTaskEnd && ev.task_key == key {
            return i
        }
    }
    return -1
}

// DecodeSysErr maps a logged SysErr code back to core.SysErr.
DecodeSysErr(errw: u32): core.SysErr {
    var err := core.SysErr.Other
    for c in 0..AllErrs.Len() {
        if u32(ErrOf(c)) == errw {
            err = ErrOf(c)
        }
    }
    return err
}

// CompleteConcurrentEvent fulfills t.events[idx] under the tape lock, copying
// its payload and applying handle creation/close mapping.
CompleteConcurrentEvent(
    t: mut Tape,
    idx: int,
    h: uint,
    out: mut []u8,
    out2: mut []u8,
    hfx: int,
    got: mut int,
): core.IoResult {
    ev := t.events.Get(idx)
    b := t.log.View()
    n := ev.n
    k := if n > out.Len() { out.Len() } else { n }
    src := ev.offset + ConcurrentHeader
    if k > 0 {
        unsafe "k <= out.Len() and ev.offset + ConcurrentHeader + n <= b.Len() were checked at parse" {
            raw.Copy(raw.DataMut(mut out[0..k]), raw.Data(b[src..src + k]), k)
        }
    }
    if n > k {
        unsafe "n - k <= out2.Len() and ev.offset + ConcurrentHeader + n <= b.Len() were checked at parse" {
            raw.Copy(raw.DataMut(mut out2[0..n - k]), raw.Data(b[src + k..src + n]), n - k)
        }
    }
    *got = n
    t.events.Mut(idx).consumed = true
    err := DecodeSysErr(ev.errw)
    var r := core.IoResult(value: ev.value, err, os: ev.os)
    if err == core.SysErr.None && hfx == HNew {
        if ev.value < 0 {
            t.diverged = true
            return Fail(core.SysErr.Canceled)
        }
        live := rt.NewSocketHandle(0, 0)
        DropHandle(t, live)
        if live == 0 || !t.hmap.Push(HPair(rec: Trunc[uint](ev.value), live)) {
            if live != 0 {
                MarkForeign(live, raw.Null[u8](), 0, 0)
                rt.Abandon(live)
            }
            return Fail(core.SysErr.NoSpace)
        }
        MarkForeign(live, raw.Null[u8](), 0, 0)
        r = core.IoResult(value: Cast[i64](live), err, os: ev.os)
    }
    if err == core.SysErr.None && hfx == HClose {
        for j in 0..t.hmap.Len() {
            if t.hmap.Get(j).live == h {
                _ = t.hmap.RemoveAt(j)
                _ = rt.CloseRuntimeHandle(h)
                break
            }
        }
    }
    return r
}

// WaitOnBarrier parks the running task on slot's static barrier word until
// bumped by WakeBarrier or timeout_ns elapses on the native timer heap. Runs
// under a NoCancel boundary scope so user scope cancels and replayed OFire
// events never abort barrier parking before the task consumes its recorded event.
WaitOnBarrier(slot: int, epoch: u32, timeout_ns: i64): bool {
    var timed_out := false
    scope guard := rt.NativeIo().NoCancel().Scope() {
        if timeout_ns > 0 {
            guard.CancelAfter(core.DurationOf(timeout_ns))
        }
        _ = task.WaitWord(BarrierWord(slot), epoch, true)
        timed_out = guard.Expired()
    }
    return timed_out
}

// TakeConcurrent matches the calling task's next recorded event in a concurrent
// trace, waits at the completion barrier until prior complete_seq events finish,
// and returns the recorded answer or fails fast on divergence.
TakeConcurrent(
    io: Io,
    op: u8,
    h: uint,
    d: u64,
    out: mut []u8,
    out2: mut []u8,
    hfx: int,
    bd: Bound,
    got: mut int,
): core.IoResult {
    *got = 0
    rt_id := CurrentRuntimeTaskId()
    for {
        e := EnterTape(io)
        if !e.ok {
            return Fail(core.SysErr.Canceled)
        }
        t := TapeOf(&e)
        if t.diverged {
            UnlockSlot(e.slot)
            return Fail(core.SysErr.Canceled)
        }
        AdvanceInstantEvents(t, e.slot)
        if t.diverged {
            WakeBarrier(e.slot)
            UnlockSlot(e.slot)
            return Fail(core.SysErr.Canceled)
        }
        ti := EnsureTaskRec(t, rt_id)
        if ti < 0 || t.diverged {
            WakeBarrier(e.slot)
            UnlockSlot(e.slot)
            return Fail(core.SysErr.Canceled)
        }
        rec := RecOf(&t, h)
        full_d := FnvU64(d, u64(rec))
        var my_key := t.task_map.Get(ti).key
        if !t.task_map.Get(ti).tag_bound && t.task_map.Get(ti).tag_base != 0 {
            my_key = BindTaggedTaskForOp(t, ti, op, full_d, out.Len() + out2.Len())
            if my_key == 0 {
                t.diverged = true
                WakeBarrier(e.slot)
                UnlockSlot(e.slot)
                return Fail(core.SysErr.Canceled)
            }
        }
        idx := FindNextTaskEvent(&t, my_key)
        if idx < 0 {
            t.diverged = true
            WakeBarrier(e.slot)
            UnlockSlot(e.slot)
            return Fail(core.SysErr.Canceled)
        }
        ev := t.events.Get(idx)
        if ev.op != op || ev.digest != full_d || ev.n > out.Len() + out2.Len() {
            t.diverged = true
            WakeBarrier(e.slot)
            UnlockSlot(e.slot)
            return Fail(core.SysErr.Canceled)
        }
        if ev.errw == u32(core.SysErr.None) && bd.max >= 0 {
            if ev.value < 0 || ev.value > bd.max || (ev.value > 0 || ev.n > 0) && i64(bd.hdr) + ev.value * i64(bd.unit) > i64(ev.n) {
                t.diverged = true
                WakeBarrier(e.slot)
                UnlockSlot(e.slot)
                return Fail(core.SysErr.Canceled)
            }
        }
        if !t.ordered || idx == t.next_idx {
            r := CompleteConcurrentEvent(t, idx, h, out, out2, hfx, got)
            if t.ordered {
                AdvanceInstantEvents(t, e.slot)
            }
            WakeBarrier(e.slot)
            UnlockSlot(e.slot)
            return r
        }
        need := t.events.Get(t.next_idx)
        if CannotEverComplete(&t, need, my_key) {
            t.diverged = true
            WakeBarrier(e.slot)
            UnlockSlot(e.slot)
            return Fail(core.SysErr.Canceled)
        }
        prev_next := t.next_idx
        t.task_map.Mut(ti).waiting = true
        t.task_map.Mut(ti).wait_idx = idx
        t.waiters += 1
        epoch := BarrierAtomic(e.slot).Load()
        timeout_ns := t.barrier_timeout_ns
        UnlockSlot(e.slot)

        timed_out := WaitOnBarrier(e.slot, epoch, timeout_ns)

        e2 := EnterTape(io)
        if !e2.ok {
            return Fail(core.SysErr.Canceled)
        }
        t2 := TapeOf(&e2)
        ti2 := FindTaskRec(&t2, rt_id)
        if ti2 >= 0 {
            t2.task_map.Mut(ti2).waiting = false
            t2.task_map.Mut(ti2).wait_idx = -1
        }
        t2.waiters -= 1
        if timed_out && !t2.diverged && t2.next_idx == prev_next {
            t2.diverged = true
            WakeBarrier(e2.slot)
            UnlockSlot(e2.slot)
            return Fail(core.SysErr.Canceled)
        }
        UnlockSlot(e2.slot)
    }
}

// ReplayDeadlineConcurrent replays a TDeadline arm op against a concurrent log.
ReplayDeadlineConcurrent(io: Io, a: uint, rec: *u8, nanos: i64): core.IoResult {
    e := EnterTape(io)
    if !e.ok {
        return Dead()
    }
    t := TapeOf(&e)
    i := FindDl(&t, a)
    var num: u64 = 0
    if i >= 0 {
        num = t.dls.Get(i).num
    } else {
        ti := EnsureTaskRec(t, CurrentRuntimeTaskId())
        if ti >= 0 && !t.task_map.Get(ti).tag_bound && t.task_map.Get(ti).tag_base != 0 {
            num = BindTaggedTaskForDeadline(t, ti, nanos)
        } else {
            num = NextTaskArmNum(t)
        }
    }
    UnlockSlot(e.slot)
    d := FnvU64(FnvI(FnvSeed, nanos), num)
    var nil1 := NoOut()
    var nil2 := NoOut()
    var got := 0
    r := TakeConcurrent(
        io,
        ODeadline,
        0,
        d,
        mut nil1,
        mut nil2,
        HNone,
        Bound(max: -1, hdr: 0, unit: 0),
        mut got,
    )
    e2 := EnterTape(io)
    if !e2.ok {
        return Dead()
    }
    t2 := TapeOf(&e2)
    if !t2.diverged && (r.value < -1 || r.value > TapeMaxInstant || r.os < 0 || r.os > 1) {
        t2.diverged = true
        WakeBarrier(e2.slot)
        UnlockSlot(e2.slot)
        return Fail(core.SysErr.Canceled)
    }
    if t2.diverged {
        UnlockSlot(e2.slot)
        return Fail(core.SysErr.Canceled)
    }
    if r.value >= 0 {
        fire := r.os == 1
        j := FindDl(&t2, a)
        if j < 0 && !t2.dls.Push(DlRec(rec: a, num, at: r.value, fired: fire, arming: false)) {
            UnlockSlot(e2.slot)
            rt.Fatal("std.sim: cannot grow a replayer's deadline list")
        }
        if j >= 0 {
            x := t2.dls.Get(j)
            t2.dls.Set(j, DlRec(rec: a, num, at: r.value, fired: x.fired || fire, arming: false))
        }
        _ = task.DeadlineSet(rec, r.value)
        if fire {
            task.DeadlineFireRec(rec)
            if !task.DeadlineExpired(rec) {
                t2.diverged = true
                WakeBarrier(e2.slot)
            }
        }
    }
    UnlockSlot(e2.slot)
    return core.IoResult(value: 0, err: r.err, os: 0)
}

// ---------------------------------------------------------------------------
// Exported concurrent replay API.

/// A Recorder configured by opts. When opts.ordered_concurrent is true, the
/// log uses the versioned concurrent trace format recording logical task
/// identity, operation IDs, start sequence and completion sequence so
/// overlapping tasks replay deterministically. Fails with OutOfMemory as
/// Recorder.New does. O(1); allocates on the process heap until Free.
export Recorder.NewWith(inner: Io, opts: RecordOptions): OutOfMemory!Recorder {
    var slot := 0
    var empty: [0]u8 = [0; 0]
    t := try NewTapeEx(
        inner,
        false,
        &empty,
        opts.ordered_concurrent,
        false,
        DefaultBarrierTimeoutNs,
        mut slot,
    )
    return Recorder(slot, t)
}

/// A Replayer configured by opts. Legacy logs replay as in Replayer.New;
/// concurrent logs match each task's operations by logical task identity and
/// enforce recorded completion order when opts.ordered_concurrent is true,
/// failing with ReplayDiverged when stalled past opts.barrier_timeout.
/// Fails with OutOfMemory as Replayer.New does. O(n) in log.Len(); allocates
/// the tape state on the process heap.
export Replayer.NewWith(log: []u8, opts: ReplayOptions): OutOfMemory!Replayer {
    var slot := 0
    conc := IsConcurrentLog(log)
    t := try NewTapeEx(core.MakeIo(
        raw.Of(&core.InertIo),
        0,
    ), true, log, conc, opts.ordered_concurrent,
        opts.barrier_timeout.Nanos(), mut slot)
    return Replayer(slot, t)
}

/// A Replayer with ordered concurrent replay enabled using DefaultReplayOptions.
/// Equivalent to Replayer.NewWith(log, DefaultReplayOptions). Fails with
/// OutOfMemory if the tape state cannot be allocated. O(n) in log.Len();
/// allocates the tape state on the process heap.
export Replayer.WithOrderedReplay(log: []u8): OutOfMemory!Replayer {
    return try Replayer.NewWith(log, DefaultReplayOptions)
}

/// Fails with ReplayDiverged if any replayed call differed from the log or
/// stalled past the barrier timeout. O(1); allocates nothing.
export Replayer.Check(&self): ReplayDiverged!void {
    if self.Diverged() {
        fail ReplayDiverged
    }
}

/// Copies the recorded I/O operation events of a concurrent trace into a, in
/// recorded completion order (internal task-exit markers omitted). Returns an
/// empty slice for legacy non-concurrent logs. Fails with OutOfMemory if a
/// cannot hold the event slice. O(events); allocates in a.
export Replayer.Events(&self, a: &Arena): OutOfMemory![]OpEvent from a {
    LockSlot(self.slot)
    var count := 0
    unsafe "the replayer owns its tape, alive until Free" {
        tp := &*self.t
        if tp.concurrent {
            for i in 0..tp.events.Len() {
                if tp.events.Get(i).op != OTaskEnd {
                    count += 1
                }
            }
        }
    }
    UnlockSlot(self.slot)
    out := try a.Slice[OpEvent](count)
    if count == 0 {
        return out[..]
    }
    LockSlot(self.slot)
    var k := 0
    unsafe "the replayer owns its tape, alive until Free; events is immutable after New" {
        tp := &*self.t
        for i in 0..tp.events.Len() {
            ev := tp.events.Get(i)
            if ev.op != OTaskEnd && k < count {
                out[k] = OpEvent(op: ev.op, op_id: ev.op_id, task_key: ev.task_key, parent_op_id: ev.parent_op_id,
                    start_seq: ev.start_seq, complete_seq: ev.complete_seq, payload_len: ev.n)
                k += 1
            }
        }
    }
    UnlockSlot(self.slot)
    return out[0..k]
}
