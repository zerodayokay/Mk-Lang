// Why: a QUIC server endpoint receives all incoming UDP datagrams on one
// socket, routes packets by connection ID without per-datagram allocation,
// enforces half-open/Retry/stateless-reset/Version-Negotiation rules, and
// owns closing/draining state after QConn is released.
//
// What: ConnSlot, EndpointShared, Endpoint (Listen, Run, Accept,
// Port, Abandon), and EndpointShared helpers called by QConn.
//
// How: EndpointShared holds the CID table, socket, datagram pool, connection
// slots, inbox notifications and a 64-entry accept queue with expiry.
// EpBox[EndpointShared] shares this state between Endpoint and accepted QConns.

import std.core
import std.crypto
import std.net
import std.sync
import std.time

// Maximum unaccepted connections queued before dropping new Initials (3.7.2).
const AcceptQueueCap: int = 64

// Number of inline inbox Notify buckets on EndpointShared.
const EpNotifyBuckets: int = 1024

// Per-connection inbox ring and post-abandon closing/draining state in Endpoint.
struct ConnSlot {
    gen_: u32
    alive: bool
    closing: bool
    ring: [ConnInboxQuota]u16
    head: int
    tail: int
    len: int
    close_state: CloseState
    close_pkt: [128]u8
    close_len: int
    cids: [16]Cid
    cid_len: int
}

EmptyConnSlot(gen_: u32): ConnSlot {
    return ConnSlot(gen_, close_state: CloseState.New(), ..zero)
}

// Records a CID on the slot so post-abandon closing cleanup can unregister all of them.
ConnSlot.TrackCid(mut self, cid: &Cid) {
    for i in 0..self.cid_len {
        if CidEqual(&self.cids[i], cid) {
            return
        }
    }
    if self.cid_len < 16 {
        self.cids[self.cid_len] = *cid
        self.cid_len += 1
    }
}

ConnSlot.UntrackCid(mut self, cid: &Cid) {
    for i in 0..self.cid_len {
        if CidEqual(&self.cids[i], cid) {
            self.cids[i] = self.cids[self.cid_len - 1]
            self.cid_len -= 1
            return
        }
    }
}

// Queued unaccepted connection on Endpoint.accept_q.
linear struct AcceptEntry {
    conn: QueuedConn
    created_at: time.Instant
}

// Mutable Endpoint state guarded by EndpointShared.st.
linear struct EndpointState {
    closed: bool
    pool: DgramPool
    demux: DemuxTable
    slots: HeapList[ConnSlot]
    free_slots: HeapList[int]
    accept_q: HeapList[AcceptEntry]
    half_open: int
    reset_limiter: ResetLimiter
    retry_key: RetryTokenKey
    cfg: EngineCfg
    alpn_buf: [255]u8
    alpn_len: int
    hs_limit: time.Duration
}

EndpointState.Free(self, h: &Heap) {
    EndpointState(pool, demux, slots, free_slots, accept_q: aq, retry_key: rk, ..) := self
    var accept_q := aq
    var retry_key := rk
    a := h.Alloc()
    retry_key.Wipe()
    for AcceptEntry(conn, ..) := accept_q.Pop() {
        conn.Unpack(h).MuxAbandon()
    }
    accept_q.FreeEmpty(a)
    slots.Free(a)
    free_slots.Free(a)
    demux.Free(a)
    pool.Free(a)
}

// Builds a [64][16]sync.Notify array (1,024 buckets) inline without heap allocation.
Notify1024(): [64][16]sync.Notify {
    return [
        Notify16(), Notify16(), Notify16(), Notify16(), Notify16(), Notify16(), Notify16(), Notify16(),
        Notify16(), Notify16(), Notify16(), Notify16(), Notify16(), Notify16(), Notify16(), Notify16(),
        Notify16(), Notify16(), Notify16(), Notify16(), Notify16(), Notify16(), Notify16(), Notify16(),
        Notify16(), Notify16(), Notify16(), Notify16(), Notify16(), Notify16(), Notify16(), Notify16(),
        Notify16(), Notify16(), Notify16(), Notify16(), Notify16(), Notify16(), Notify16(), Notify16(),
        Notify16(), Notify16(), Notify16(), Notify16(), Notify16(), Notify16(), Notify16(), Notify16(),
        Notify16(), Notify16(), Notify16(), Notify16(), Notify16(), Notify16(), Notify16(), Notify16(),
        Notify16(), Notify16(), Notify16(), Notify16(), Notify16(), Notify16(), Notify16(), Notify16(),
    ]
}

// Reference-counted shared server endpoint hub.
linear struct EndpointShared {
    h: &Heap
    nc: Io
    sock: net.SharedDatagram
    static_key: [32]u8
    tls_cfg: OwnedTlsCfg
    notifies: [64][16]sync.Notify
    accept_notify: sync.Notify
    st: Mutex[EndpointState]
}

EndpointShared.Free(self, h: &Heap) {
    EndpointShared(sock, static_key: sk, tls_cfg, st, ..) := self
    var static_key := sk
    crypto.Wipe(mut static_key)
    tls_cfg.Free(h.Alloc())
    sock.Close()
    st.Into().Free(h)
}

// Returns the inbox Notify for connection slot idx. O(1).
EndpointShared.InboxNotify(&self, idx: int): &sync.Notify {
    b := idx % EpNotifyBuckets
    return &self.notifies[b / 16][b % 16]
}

EndpointShared.WakeSlot(&self, idx: int, total_slots: int) {
    b := idx % EpNotifyBuckets
    if total_slots > EpNotifyBuckets {
        self.notifies[b / 16][b % 16].NotifyAll()
    } else {
        self.notifies[b / 16][b % 16].NotifyOne()
    }
}

// Sends one datagram on the endpoint UDP socket.
EndpointShared.SendDatagram(&self, io: Io, data: []u8, to: net.Addr): net.Error!void {
    try self.sock.Send(io, data, some(to))
}

// Sends a batch of seg-byte datagrams on the endpoint UDP socket.
EndpointShared.SendBatch(&self, io: Io, buf: []u8, seg: int, to: net.Addr): net.Error!void {
    try self.sock.SendBatch(io, buf, seg, some(to))
}

// Pops one pool slot index from connection slot idx's ring, or none. O(1).
EndpointShared.PopInbox(&self, idx: int, gen_: u32): ?u16 {
    nc := self.nc
    var g := self.st.Lock(nc).Must()
    s := g.Mut()
    if idx < 0 || idx >= s.slots.Len() {
        g.Unlock()
        return none
    }
    items := s.slots.ItemsMut()
    if !items[idx].alive || items[idx].gen_ != gen_ || items[idx].len == 0 {
        g.Unlock()
        return none
    }
    slot_idx := items[idx].ring[items[idx].head]
    items[idx].head = (items[idx].head + 1) % ConnInboxQuota
    items[idx].len -= 1
    g.Unlock()
    return some(slot_idx)
}

// Copies datagram bytes out of pool slot idx and returns the slot to DgramPool. O(len).
EndpointShared.ReadAndFreeSlot(&self, slot_idx: u16, dst: mut []u8): (len: int, from: net.Addr) {
    nc := self.nc
    var g := self.st.Lock(nc).Must()
    s := g.Mut()
    ps := s.pool.SlotRef(slot_idx)
    n := if ps.len < dst.Len() { ps.len } else { dst.Len() }
    (mut dst[0..n]).CopyFrom(ps.data[0..n])
    from := ps.from
    s.pool.FreeSlot(slot_idx)
    g.Unlock()
    return (len: n, from)
}

EndpointShared.DecHalfOpen(&self) {
    nc := self.nc
    var g := self.st.Lock(nc).Must()
    s := g.Mut()
    if s.half_open > 0 {
        s.half_open -= 1
    }
    g.Unlock()
}

EndpointShared.RetireHandshakeCids(&self, orig_dcid: &Cid, retry_scid: ?Cid) {
    nc := self.nc
    var g := self.st.Lock(nc).Must()
    s := g.Mut()
    s.demux.Remove(orig_dcid)
    if r := retry_scid {
        s.demux.Remove(&r)
    }
    g.Unlock()
}

EndpointShared.RetireLocalCid(&self, cid: &Cid) {
    nc := self.nc
    var g := self.st.Lock(nc).Must()
    s := g.Mut()
    s.demux.Remove(cid)
    g.Unlock()
}

EndpointShared.UnregisterConnCids(&self, cids: &CidState, orig_dcid: &Cid, retry_scid: ?Cid) {
    nc := self.nc
    var g := self.st.Lock(nc).Must()
    s := g.Mut()
    s.demux.Remove(orig_dcid)
    if r := retry_scid {
        s.demux.Remove(&r)
    }
    for i in 0..cids.local.Len() {
        s.demux.Remove(&cids.local[i].cid)
    }
    g.Unlock()
}

// Issues spare local CIDs for conn up to min(peer_active_limit, 4) and registers them in demux.
EndpointShared.IssueSpareCids(&self, io: Io, e: mut Engine) {
    nc := io.NoCancel()
    a := e.h.Alloc()
    cap_lim := if e.cids.peer_active_limit < OurActiveCidLimit { Cast[int](e.cids.peer_active_limit) } else { Cast[int](OurActiveCidLimit) }
    for e.cids.ActiveLocalCount() < cap_lim && e.cids.local_total_issued < MaxIssuedCids {
        cand := RandomLocalCid(nc) else break
        if e.cids.HasLocalCid(&cand) {
            continue
        }
        var g := self.st.Lock(nc).Must()
        s := g.Mut()
        // Never collide with any live or closing CID on this endpoint.
        if s.demux.Lookup(&cand).IsSome() {
            g.Unlock()
            continue
        }
        if entry := e.cids.IssueLocal(a, &cand) else { none } {
            _ = s.demux.Insert(self.h.Alloc(), &entry.cid, e.ep_conn_idx, e.ep_conn_gen) else {}
            if e.ep_conn_idx >= 0 && e.ep_conn_idx < s.slots.Len() {
                slots := s.slots.ItemsMut()
                slots[e.ep_conn_idx].TrackCid(&entry.cid)
            }
        }
        g.Unlock()
    }
}

// Hands closing packet + 3*PTO state to Endpoint when QConn.MuxClose completes.
EndpointShared.SetClosingState(
    &self,
    idx: int,
    gen_: u32,
    pkt: []u8,
    until: time.Instant,
    val_addr: net.Addr,
    has_val: bool,
) {
    nc := self.nc
    var g := self.st.Lock(nc).Must()
    s := g.Mut()
    if idx < 0 || idx >= s.slots.Len() {
        g.Unlock()
        return
    }
    items := s.slots.ItemsMut()
    if items[idx].gen_ != gen_ {
        g.Unlock()
        return
    }
    items[idx].alive = false
    items[idx].closing = true
    items[idx].close_state = CloseState.New()
    items[idx].close_state.phase = ClosePhase.Closing
    items[idx].close_state.until = some(until)
    items[idx].close_state.SetKeyless(true)
    if has_val {
        items[idx].close_state.SetValidatedAddr(val_addr)
    }
    n := if pkt.Len() < 128 { pkt.Len() } else { 128 }
    (mut items[idx].close_pkt[0..n]).CopyFrom(pkt[0..n])
    items[idx].close_len = n
    g.Unlock()
}

// Releases a ConnSlot when QConn.Abandon runs (keeping it if closing until 3*PTO expires).
EndpointShared.ReleaseConn(&self, h: &Heap, idx: int, gen_: u32) {
    _ = h
    nc := self.nc
    var g := self.st.Lock(nc).Must()
    s := g.Mut()
    if idx < 0 || idx >= s.slots.Len() {
        g.Unlock()
        return
    }
    items := s.slots.ItemsMut()
    if items[idx].gen_ != gen_ {
        g.Unlock()
        return
    }
    for items[idx].len > 0 {
        slot_idx := items[idx].ring[items[idx].head]
        items[idx].head = (items[idx].head + 1) % ConnInboxQuota
        items[idx].len -= 1
        s.pool.FreeSlot(slot_idx)
    }
    items[idx].alive = false
    if !items[idx].closing {
        for i in 0..items[idx].cid_len {
            s.demux.Remove(&items[idx].cids[i])
        }
        items[idx].cid_len = 0
        items[idx].gen_ += 1
        s.free_slots.Push(self.h.Alloc(), idx) else {}
    }
    g.Unlock()
}

// Sweeps expired closing slots under st lock.
SweepClosingLocked(s: mut EndpointState, a: &Alloc, now: time.Instant) {
    items := s.slots.ItemsMut()
    for i in 0..items.Len() {
        if items[i].closing && items[i].close_state.Expired(now) {
            items[i].closing = false
            items[i].close_len = 0
            for k in 0..items[i].cid_len {
                s.demux.Remove(&items[i].cids[k])
            }
            items[i].cid_len = 0
            items[i].gen_ += 1
            s.free_slots.Push(a, i) else {}
        }
    }
}

// Removes the oldest unaccepted connection from accept_q if it has outlived
// the handshake limit. The caller abandons it after unlocking st: QConn's
// MuxAbandon locks st itself, and it is what lowers half_open. O(queue).
PopExpiredAcceptLocked(s: mut EndpointState, now: time.Instant): ?QueuedConn {
    if s.accept_q.Len() == 0 {
        return none
    }
    age := now.Since(s.accept_q[0].created_at)
    if age.Nanos() < s.hs_limit.Nanos() {
        return none
    }
    AcceptEntry(conn, ..) := s.accept_q.Remove(0)
    return some(conn)
}

// Abandons, one at a time and with st unlocked, every unaccepted connection
// that has outlived the handshake limit. Allocates nothing.
EndpointShared.ExpireAccept(&self, nc: Io, now: time.Instant) {
    for {
        var g := self.st.Lock(nc).Must()
        s := g.Mut()
        expired := PopExpiredAcceptLocked(s, now)
        g.Unlock()
        qc := expired else return
        qc.Unpack(self.h).MuxAbandon()
    }
}

// Abandons an expired connection popped under st, then the rest, with st
// unlocked.
EndpointShared.AbandonExpired(&self, nc: Io, now: time.Instant, expired: ?QueuedConn) {
    if qc := expired {
        qc.Unpack(self.h).MuxAbandon()
        self.ExpireAccept(nc, now)
    }
}

// Allocates a free ConnSlot inside EndpointState.
AllocConnSlotLocked(s: mut EndpointState, a: &Alloc): OutOfMemory!(idx: int, gen_: u32) {
    if s.free_slots.Len() > 0 {
        idx := s.free_slots.Pop().Must()
        items := s.slots.ItemsMut()
        items[idx].alive = true
        items[idx].closing = false
        items[idx].head = 0
        items[idx].tail = 0
        items[idx].len = 0
        items[idx].cid_len = 0
        return (idx, gen_: items[idx].gen_)
    }
    idx := s.slots.Len()
    var slot := EmptyConnSlot(1)
    slot.alive = true
    try s.slots.Push(a, slot)
    return (idx, gen_: 1)
}

// Returns a slot AllocConnSlotLocked gave out, unused, to the free list.
FreeConnSlotLocked(s: mut EndpointState, a: &Alloc, idx: int) {
    items := s.slots.ItemsMut()
    items[idx].alive = false
    items[idx].gen_ += 1
    s.free_slots.Push(a, idx) else {}
}

// Abandons a connection the endpoint created but could not queue, so never
// counted in half_open. Call it with st unlocked.
AbandonUncounted(h: &Heap, orphan: ?QueuedConn) {
    if qb := orphan {
        qb.Unpack(h).MuxAbandonUncounted()
    }
}

// Copies a datagram payload and source address into PoolSlot ps.
WritePoolSlot(ps: mut PoolSlot, dgram: []u8, from: net.Addr) {
    n := if dgram.Len() < PoolSlotBytes { dgram.Len() } else { PoolSlotBytes }
    (mut ps.data[0..n]).CopyFrom(dgram[0..n])
    ps.len = n
    ps.from = from
}

// Pushes dgram into ConnSlot idx's inbox ring; returns false if pool or quota full.
PushToSlotLocked(
    s: mut EndpointState,
    a: &Alloc into s,
    idx: int,
    dgram: []u8,
    from: net.Addr,
): bool {
    items := s.slots.ItemsMut()
    if items[idx].len >= ConnInboxQuota {
        return false
    }
    pidx := s.pool.AllocSlot(a) else return false
    WritePoolSlot(s.pool.SlotMut(pidx), dgram, from)
    items[idx].ring[items[idx].tail] = pidx
    items[idx].tail = (items[idx].tail + 1) % ConnInboxQuota
    items[idx].len += 1
    return true
}

// Sends a stateless INVALID_TOKEN close packet in Initial space.
BuildInvalidTokenClose(
    client_dcid: &Cid,
    client_scid: &Cid,
    out: mut []u8,
    now: time.Instant,
): int {
    var keys := KeyRing.New(client_dcid, false)
    defer keys.Wipe()
    scid := Zero[Cid]()
    var plain: [64]u8 = [0; 64]
    wn := WriteConnectionClose(mut plain, ErrInvalidToken, 0, b"", false) else return 0
    plen := PadPlain(mut plain, wn, 1, 0)
    hdr := WriteLongHeader(out, PktInitial, client_scid, &scid, b"", plen + 16, 0, 1) else return 0
    return keys.SealPacket(
        Space.Initial,
        0,
        hdr.header_len,
        hdr.pn_offset,
        1,
        plain[0..plen],
        out,
        now,
        time.Millis(999),
    ) else { 0 }
}

// Dispatches one non-new-Initial datagram under EndpointShared lock. An
// expired unaccepted connection it pops comes back for the caller to
// abandon after the lock is released.
EndpointShared.DispatchLocked(
    &self,
    nc: Io,
    now: time.Instant,
    parsed: &Parsed,
    dgram: []u8,
    from: net.Addr,
    reply_buf: mut []u8,
): (reply_len: int, wake_slot: int, wake_slots_n: int, expired: ?QueuedConn) {
    a := self.h.Alloc()
    var g := self.st.Lock(nc).Must()
    s := g.Mut()
    if s.closed {
        g.Unlock()
        return (reply_len: 0, wake_slot: -1, wake_slots_n: 0, expired: none)
    }
    SweepClosingLocked(s, a, now)
    expired := PopExpiredAcceptLocked(s, now)

    var reply_len := 0
    var wake_slot := -1
    var wake_slots_n := 0
    match *parsed {
        .VersionNeg {
            // Never answer VN with VN.
        }
        .Retry {
            // Server drops Retry packets.
        }
        .UnknownVersion(hdr) {
            if dgram.Len() >= MinInitialDatagramLen {
                vers: [1]u32 = [Version1]
                reply_len = WriteVersionNeg(reply_buf, 0x40, hdr.scid, hdr.dcid, &vers)
                if reply_len > dgram.Len() {
                    reply_len = 0
                }
            }
        }
        .Short(hdr, ..) {
            if hit := s.demux.Lookup(&hdr.dcid) {
                items := s.slots.ItemsMut()
                if items[hit.idx].gen_ == hit.gen_ {
                    if items[hit.idx].closing {
                        if items[hit.idx].close_state.Answer(
                            &from,
                            dgram.Len(),
                            items[hit.idx].close_len,
                        ) {
                            cl := items[hit.idx].close_len
                            (mut reply_buf[0..cl]).CopyFrom(items[hit.idx].close_pkt[0..cl])
                            reply_len = cl
                        }
                    } else if items[hit.idx].alive {
                        if PushToSlotLocked(s, a, hit.idx, dgram, from) {
                            wake_slot = hit.idx
                            wake_slots_n = s.slots.Len()
                        }
                    }
                }
            } else if dgram.Len() > MinShortPacketLen && hdr.dcid.n == LocalCidLen {
                // Stateless reset for unknown short-header CID.
                if s.reset_limiter.Allow(now) {
                    tok := MakeStatelessResetToken(&self.static_key, &hdr.dcid)
                    reply_len = WriteStatelessReset(nc, reply_buf, &tok, dgram.Len())
                }
            }
        }
        .Long(hdr, ..) {
            if hit := s.demux.Lookup(&hdr.dcid) {
                if hdr.kind == PktInitial && dgram.Len() < MinInitialDatagramLen {
                    // Server drops Initial in datagram under 1200 bytes.
                    _ = 0
                } else {
                    items := s.slots.ItemsMut()
                    if items[hit.idx].gen_ == hit.gen_ {
                        if items[hit.idx].closing {
                            if items[hit.idx].close_state.Answer(
                                &from,
                                dgram.Len(),
                                items[hit.idx].close_len,
                            ) {
                                cl := items[hit.idx].close_len
                                (mut reply_buf[0..cl]).CopyFrom(items[hit.idx].close_pkt[0..cl])
                                reply_len = cl
                            }
                        } else if items[hit.idx].alive {
                            if PushToSlotLocked(s, a, hit.idx, dgram, from) {
                                wake_slot = hit.idx
                                wake_slots_n = s.slots.Len()
                            }
                        }
                    }
                }
            } else if hdr.kind == PktInitial && dgram.Len() >= MinInitialDatagramLen {
                var addr_val := false
                var invalid_tok := false
                if hdr.token.Len() > 0 {
                    now_ns := InstantNanos(now)
                    match VerifyRetryToken(
                        &s.retry_key,
                        hdr.token,
                        &from,
                        now_ns,
                        RetryTokenMaxAgeNs,
                    ) {
                        .Valid(..) {
                            addr_val = true
                        }
                        .InvalidRetry { invalid_tok = true }
                        .NotRetry {}
                    }
                }
                if invalid_tok {
                    reply_len = BuildInvalidTokenClose(&hdr.dcid, &hdr.scid, reply_buf, now)
                } else {
                    send_retry := !addr_val && ((s.cfg.retry_above <= 0) || (s.cfg.retry_above < s.cfg.half_open && s.half_open > s.cfg.retry_above))
                    if send_retry {
                        var new_scid := RandomLocalCid(nc) else { Zero[Cid]() }
                        if new_scid.n == LocalCidLen && !CidEqual(&new_scid, &hdr.dcid) {
                            var tok_buf: [MaxRetryTokenLen]u8 = [0; MaxRetryTokenLen]
                            now_ns := InstantNanos(now)
                            tlen := MakeRetryToken(
                                nc,
                                &s.retry_key,
                                &from,
                                &hdr.dcid,
                                now_ns,
                                mut tok_buf,
                            )
                            if tlen > 0 {
                                reply_len = WriteRetryPacket(
                                    reply_buf,
                                    &hdr.scid,
                                    &new_scid,
                                    tok_buf[0..tlen],
                                    &hdr.dcid,
                                )
                            }
                        }
                    }
                }
            }
        }
    }
    g.Unlock()
    return (reply_len, wake_slot, wake_slots_n, expired)
}

// Dispatches one received UDP datagram on the server endpoint.
EndpointShared.DispatchDatagram(&self, io: Io, dgram: []u8, from: net.Addr) {
    nc := io.NoCancel()
    now := time.Now(nc)

    parsed := ParsePacket(dgram, LocalCidLen) else return

    var reply_buf: [MaxSendDatagram]u8 = [0; MaxSendDatagram]
    res := self.DispatchLocked(nc, now, &parsed, dgram, from, mut reply_buf)
    (reply_len, wake_slot, wake_slots_n, expired) := res
    self.AbandonExpired(nc, now, expired)
    if wake_slot >= 0 {
        self.WakeSlot(wake_slot, wake_slots_n)
    }
    if reply_len > 0 {
        self.SendDatagram(nc, reply_buf[0..reply_len], from) else {}
    }
}

// Bound server QUIC endpoint implementing net.MuxListening.
linear view struct Endpoint {
    h: &Heap
    core: EpBox[EndpointShared]
}

// Binds UDP on addr and creates a server Endpoint (Section 3.7).
Endpoint.Listen(h: &Heap, io: Io, cfg: &Config, addr: str, alpn: str): net.Error!Endpoint from h {
    core.SyncCancel(io) else fail Canceled
    var udp := try net.Bind(io, addr)
    udp.SetBuffers(2 * 1024 * 1024, 0) else {}
    SetDontFragmentUdp(&udp)
    nc := io.NoCancel()
    // A failed draw leaves its buffer all zeros: a zero static key would make
    // every stateless-reset token forgeable, so Listen fails instead.
    var static_key: [32]u8 = [0; 32]
    crypto.Random(nc, mut static_key) else {
        udp.Close()
        fail Canceled
    }
    var rng_b: [8]u8 = [0; 8]
    crypto.Random(nc, mut rng_b) else {
        udp.Close()
        fail Canceled
    }
    seed := (Cast[u64](ReadBe32(&rng_b, 0)) << 32) | Cast[u64](ReadBe32(&rng_b, 4))
    var rk := RetryTokenKey.New(nc) else {
        udp.Close()
        fail Canceled
    }
    a := h.Alloc()
    var demux := DemuxTable.New(a, seed) else {
        rk.Wipe()
        udp.Close()
        fail OutOfMemory
    }
    var tls_owned := OwnedTlsCfg.New(a, cfg.Tls()) else {
        demux.Free(a)
        rk.Wipe()
        udp.Close()
        fail OutOfMemory
    }
    var alpn_buf: [255]u8 = [0; 255]
    ab := alpn.AsBytes()
    alen := if ab.Len() < 255 { ab.Len() } else { 255 }
    (mut alpn_buf[0..alen]).CopyFrom(ab[0..alen])

    st := EndpointState(
        closed: false,
        pool: DgramPool.New(a),
        demux,
        slots: HeapList[ConnSlot].New(a),
        free_slots: HeapList[int].New(a),
        accept_q: HeapList[AcceptEntry].New(a),
        half_open: 0,
        reset_limiter: ResetLimiter.New(),
        retry_key: rk,
        cfg: cfg.ToEngineCfg(),
        alpn_buf,
        alpn_len: alen,
        hs_limit: cfg.Tls().handshake,
    )
    var shared := EndpointShared(
        h,
        nc,
        sock: udp.Share(),
        static_key,
        tls_cfg: tls_owned,
        notifies: Notify1024(),
        accept_notify: sync.Notify.New(),
        st: Mutex[EndpointState].New(st),
    )
    box := EpBox[EndpointShared].New(h, shared) else {
        shared.Free(h)
        fail OutOfMemory
    }
    return Endpoint(h, core: box)
}

// Returns the bound UDP port. O(1).
Endpoint.EpPort(&self): int {
    return self.core.Ref().sock.Port()
}

// Runs the demux receive loop until io's scope is cancelled (Section 3.7.1).
Endpoint.EpRun(&self, io: Io): net.Error!void {
    ep_ref := self.core.Ref()
    var rx_buf: [PoolSlotBytes]u8 = [0; PoolSlotBytes]
    for {
        got := ep_ref.sock.Recv(io, mut rx_buf) else e fail e
        DispatchWithEp(&self.core, io, rx_buf[0..got.n], got.peer)
    }
}

// Creates the server QConn for a new Initial with a cloned EpBox and moves
// it into room; none on failure, with the clone and room released.
CreateServerQConnOpt(
    h: &Heap,
    nc: Io,
    ep_box: &EpBox[EndpointShared],
    conn_idx: int,
    conn_gen: u32,
    client_scid: &Cid,
    first_dcid: &Cid,
    orig_dcid: &Cid,
    retry_scid: ?Cid,
    local_scid: &Cid,
    from: net.Addr,
    addr_val: bool,
    cfg: &EngineCfg,
    alpn: str,
    room: QueuedConnRoom,
): ?QueuedConn {
    ep_clone := ep_box.Clone(h)
    qc := QConn.NewServer(
        h,
        nc,
        ep_clone,
        conn_idx,
        conn_gen,
        client_scid,
        first_dcid,
        orig_dcid,
        retry_scid,
        local_scid,
        from,
        addr_val,
        cfg,
        alpn,
    ) else {
        if es := ep_clone.Release(h) {
            es.Free(h)
        }
        room.Release(h)
        return none
    }
    return some(room.Fill(qc))
}

// What AdmitInitialLocked decided, for the caller to act on with st unlocked.
struct AdmitOut {
    reply_len: int
    wake_slot: int
    wake_total: int
    wake_accept: bool
}

// Handles a long-header Initial whose DCID was unknown, under the st lock:
// routes it if the DCID is now known, answers INVALID_TOKEN or Retry, or
// admits a new connection into accept_q and counts it in half_open. A Retry
// token is redeemed once the Initial passes the half-open, accept-queue and
// CID checks, before the connection is allocated; a token already redeemed
// is answered with INVALID_TOKEN and opens nothing. A
// connection it created but could not queue comes back as orphan, never
// counted in half_open, for the caller to abandon with st unlocked:
// MuxAbandon locks st.
AdmitInitialLocked(
    s: mut EndpointState,
    ep_box: &EpBox[EndpointShared],
    nc: Io,
    now: time.Instant,
    hdr: &LongHeader,
    dgram: []u8,
    from: net.Addr,
    reply_buf: mut []u8,
): (out: AdmitOut, orphan: ?QueuedConn) {
    h := ep_box.Ref().h
    a := h.Alloc()
    var out := AdmitOut(reply_len: 0, wake_slot: -1, wake_total: 0, wake_accept: false)
    if hit := s.demux.Lookup(&hdr.dcid) {
        items := s.slots.ItemsMut()
        if items[hit.idx].gen_ == hit.gen_ && items[hit.idx].alive {
            if PushToSlotLocked(s, a, hit.idx, dgram, from) {
                out.wake_slot = hit.idx
                out.wake_total = s.slots.Len()
            }
        }
        return (out, orphan: none)
    }
    var addr_val := false
    var orig_dcid := hdr.dcid
    var rscid: ?Cid = none
    if hdr.token.Len() > 0 {
        now_ns := InstantNanos(now)
        match VerifyRetryToken(&s.retry_key, hdr.token, &from, now_ns, RetryTokenMaxAgeNs) {
            .Valid(odcid) {
                addr_val = true
                orig_dcid = odcid
                rscid = some(hdr.dcid)
            }
            .InvalidRetry {
                out.reply_len = BuildInvalidTokenClose(&hdr.dcid, &hdr.scid, reply_buf, now)
                return (out, orphan: none)
            }
            .NotRetry {}
        }
    }
    if !addr_val && s.half_open >= s.cfg.half_open && s.cfg.retry_above >= s.cfg.half_open {
        return (out, orphan: none)
    }
    send_retry := !addr_val && ((s.cfg.retry_above <= 0) || (s.cfg.retry_above < s.cfg.half_open && s.half_open > s.cfg.retry_above))
    if send_retry {
        new_scid := RandomLocalCid(nc) else { Zero[Cid]() }
        if new_scid.n == LocalCidLen && !CidEqual(&new_scid, &hdr.dcid) {
            var tok_buf: [MaxRetryTokenLen]u8 = [0; MaxRetryTokenLen]
            now_ns := InstantNanos(now)
            tlen := MakeRetryToken(nc, &s.retry_key, &from, &hdr.dcid, now_ns, mut tok_buf)
            if tlen > 0 {
                out.reply_len = WriteRetryPacket(
                    reply_buf,
                    &hdr.scid,
                    &new_scid,
                    tok_buf[0..tlen],
                    &hdr.dcid,
                )
            }
        }
        return (out, orphan: none)
    }
    if s.half_open >= s.cfg.half_open || s.accept_q.Len() >= AcceptQueueCap {
        return (out, orphan: none)
    }
    var local_scid := RandomLocalCid(nc) else { Zero[Cid]() }
    var attempts := 0
    for attempts < 8 && (local_scid.n != LocalCidLen || s.demux.Lookup(&local_scid).IsSome()) {
        local_scid = RandomLocalCid(nc) else { Zero[Cid]() }
        attempts += 1
    }
    if local_scid.n != LocalCidLen || s.demux.Lookup(&local_scid).IsSome() {
        return (out, orphan: none)
    }
    // A Retry token opens one connection (RFC 9000 8.1.4). It is spent here,
    // after the half-open, accept-queue and CID checks, so an Initial they
    // drop leaves it unspent for the client's retransmission. An allocation
    // failure below leaves it spent: that retransmission gets INVALID_TOKEN.
    if addr_val {
        match s.retry_key.Redeem(hdr.token, &from, InstantNanos(now), RetryTokenMaxAgeNs) {
            .Valid {}
            _ {
                out.reply_len = BuildInvalidTokenClose(&hdr.dcid, &hdr.scid, reply_buf, now)
                return (out, orphan: none)
            }
        }
    }
    slot := AllocConnSlotLocked(s, a) else return (out, orphan: none)
    // The queue box is allocated before the connection: a connection that
    // exists cannot be dropped while st is held, so no allocation of its own
    // may fail between its creation and the queue.
    room := QueuedConnRoom.Reserve(h) else {
        FreeConnSlotLocked(s, a, slot.idx)
        return (out, orphan: none)
    }
    alpn_s := str.From(s.alpn_buf[0..s.alpn_len]).Must()
    cfg_copy := s.cfg
    qbox := CreateServerQConnOpt(
        h,
        nc,
        ep_box,
        slot.idx,
        slot.gen_,
        &hdr.scid,
        &hdr.dcid,
        &orig_dcid,
        rscid,
        &local_scid,
        from,
        addr_val,
        &cfg_copy,
        alpn_s,
        room,
    ) else {
        FreeConnSlotLocked(s, a, slot.idx)
        return (out, orphan: none)
    }
    _ = s.demux.Insert(a, &local_scid, slot.idx, slot.gen_) else {}
    _ = s.demux.Insert(a, &hdr.dcid, slot.idx, slot.gen_) else {}
    slots_m := s.slots.ItemsMut()
    slots_m[slot.idx].TrackCid(&local_scid)
    slots_m[slot.idx].TrackCid(&hdr.dcid)
    pushed := PushToSlotLocked(s, a, slot.idx, dgram, from)
    var ae := AcceptEntry(conn: qbox, created_at: now)
    s.accept_q.Push(a, ae) else {
        AcceptEntry(conn: qb, ..) := ae
        return (out, orphan: some(qb))
    }
    s.half_open += 1
    out.wake_accept = true
    if pushed {
        out.wake_slot = slot.idx
        out.wake_total = s.slots.Len()
    }
    return (out, orphan: none)
}

// Dispatches a datagram using the Endpoint's EpBox so newly accepted QConns
// receive cloned EpBox handles.
DispatchWithEp(ep_box: &EpBox[EndpointShared], io: Io, dgram: []u8, from: net.Addr) {
    ep_ref := ep_box.Ref()
    h := ep_ref.h
    nc := io.NoCancel()
    now := time.Now(nc)
    a := h.Alloc()

    parsed := ParsePacket(dgram, LocalCidLen) else return

    // Fast path for non-new-connection packets: delegate directly to DispatchDatagram,
    // except Long PktInitial with unknown DCID which creates QConn with a cloned EpBox.
    var is_new_initial := false
    match parsed {
        .Long(hdr, ..) {
            if hdr.kind == PktInitial && dgram.Len() >= MinInitialDatagramLen {
                known: bool
                {
                    var g := ep_ref.st.Lock(nc).Must()
                    defer g.Unlock()
                    known = g.Mut().demux.Lookup(&hdr.dcid).IsSome()
                }
                if !known {
                    is_new_initial = true
                }
            }
        }
        _ {}
    }
    if !is_new_initial {
        ep_ref.DispatchDatagram(io, dgram, from)
        return
    }

    // Handle new Initial packet with potential QConn creation (requiring ep_box.Clone()).
    var reply_buf: [MaxSendDatagram]u8 = [0; MaxSendDatagram]
    match parsed {
        .Long(hdr, ..) {
            var g := ep_ref.st.Lock(nc).Must()
            s := g.Mut()
            if s.closed {
                g.Unlock()
                return
            }
            SweepClosingLocked(s, a, now)
            expired := PopExpiredAcceptLocked(s, now)
            res := AdmitInitialLocked(s, ep_box, nc, now, &hdr, dgram, from, mut reply_buf)
            g.Unlock()
            (out, orphan) := res
            AbandonUncounted(h, orphan)
            ep_ref.AbandonExpired(nc, now, expired)
            if out.wake_slot >= 0 {
                ep_ref.WakeSlot(out.wake_slot, out.wake_total)
            }
            if out.wake_accept {
                ep_ref.accept_notify.NotifyOne()
            }
            if out.reply_len > 0 {
                ep_ref.SendDatagram(nc, reply_buf[0..out.reply_len], from) else {}
            }
        }
        _ {}
    }
}

// Pops the next incoming connection from accept_q under st lock. An
// expired one comes back as expired instead, for the caller to abandon with
// st unlocked before it asks again.
EndpointShared.PopAcceptLocked(
    &self,
    nc: Io,
): (picked: ?QueuedConn, closed: bool, expired: ?QueuedConn) {
    var g := self.st.Lock(nc).Must()
    s := g.Mut()
    if x := PopExpiredAcceptLocked(s, time.Now(nc)) {
        g.Unlock()
        return (picked: none, closed: false, expired: some(x))
    }
    var closed := false
    picked := if s.accept_q.Len() > 0 {
        AcceptEntry(conn, ..) := s.accept_q.Remove(0)
        some(conn)
    } else {
        if s.closed {
            closed = true
        }
        none
    }
    g.Unlock()
    return (picked, closed, expired: none)
}

// Marks the endpoint closed and pops one queued connection under st lock,
// for the caller to abandon with st unlocked; none once accept_q is empty.
EndpointShared.CloseAndPopAccept(&self, nc: Io): ?QueuedConn {
    var g := self.st.Lock(nc).Must()
    s := g.Mut()
    s.closed = true
    picked := if s.accept_q.Len() > 0 {
        AcceptEntry(conn, ..) := s.accept_q.Remove(0)
        some(conn)
    } else {
        none
    }
    g.Unlock()
    return picked
}

// Accepts the next queued incoming connection, wrapping it in net.Mux on h.
Endpoint.EpAccept(&self, h: &Heap, io: Io): net.Error!net.Mux from h {
    ep_ref := self.core.Ref()
    nc := io.NoCancel()
    for {
        res := ep_ref.PopAcceptLocked(nc)
        (picked, closed, expired) := res
        var swept := false
        if x := expired {
            x.Unpack(self.h).MuxAbandon()
            swept = true
        }
        if raw_qc := picked {
            qc := raw_qc.Unpack(h)
            var empty_qc: ?QConn = none
            var b := Box[?QConn].New(h.Alloc(), empty_qc) else {
                if x := empty_qc {
                    x.MuxAbandon()
                }
                qc.MuxAbandon()
                fail OutOfMemory
            }
            sb := core.SealedBox.Fill[QConn](b, qc)
            return net.Mux.Of[QConn](h, sb)
        }
        if closed {
            fail Closed
        }
        if !swept {
            try ep_ref.accept_notify.Wait(io)
        }
    }
}

// Closes the endpoint accept queue and releases Endpoint's handle to EndpointShared.
Endpoint.EpAbandon(self) {
    Endpoint(h, core) := self
    ep_ref := core.Ref()
    nc := ep_ref.nc
    for qc := ep_ref.CloseAndPopAccept(nc) {
        qc.Unpack(h).MuxAbandon()
    }
    ep_ref.accept_notify.NotifyAll()
    if es := core.Release(h) {
        es.Free(h)
    }
}
