// Why: a ledger must reject impossible transfers before acknowledging them
// and find corrupted or reordered records during recovery.
// What: Transfer, Ledger, the journal frame codec and the checkpoint codec.
// How: eight accounts share a fixed supply of credits. Each fixed-width
// little-endian frame includes the previous frame's CRC32C and its own.
// CRC detects accidental damage. It does not authenticate a writer.

import std.hash

const Accounts = 8
const Opening: u32 = 10000
const Supply: u32 = 80000
const MaxFrames = 8192
const FrameBytes = 24
const HeaderBytes = 12
const SnapshotBytes = HeaderBytes + Accounts * 4 + 4
const FrameMagic: u32 = 0x31584E54
const SnapshotMagic: u32 = 0x31504E53

error BadFrame
error BadSnapshot
error OutOfOrder
error Rejected
error JournalFull
error Mismatch

type LedgerError = BadFrame | BadSnapshot | OutOfOrder | Rejected | JournalFull | Mismatch

struct Transfer {
    src: int
    dst: int
    amount: u32
}

struct Ledger {
    balances: [Accounts]u32
    seq: int
    digest: u32
}

Ledger.New(): Ledger {
    return Ledger(balances: [Opening; Accounts], seq: 0, digest: 0)
}

Ledger.Same(&self, other: &Ledger): bool {
    if self.seq != other.seq || self.digest != other.digest {
        return false
    }
    for i in 0..Accounts {
        if self.balances[i] != other.balances[i] {
            return false
        }
    }
    return true
}

Ledger.Check(&self): bool {
    // Subtraction from the remaining supply is safe even on a damaged
    // checkpoint with several balances near the maximum u32.
    var remaining := Supply
    for amount in self.balances {
        if amount > remaining {
            return false
        }
        remaining -= amount
    }
    return remaining == 0 && self.seq >= 0 && self.seq <= MaxFrames
}

Ledger.Apply(mut self, t: Transfer, digest: u32): Rejected|JournalFull!void {
    if self.seq == MaxFrames {
        fail JournalFull
    }
    if t.src < 0 || t.src >= Accounts || t.dst < 0 || t.dst >= Accounts || t.src == t.dst {
        fail Rejected
    }
    if t.amount == 0 || t.amount > self.balances[t.src] {
        fail Rejected
    }
    // A valid ledger conserves Supply. The recipient can hold at most
    // Supply minus the sender's balance before this transfer.
    self.balances[t.src] -= t.amount
    self.balances[t.dst] += t.amount
    self.seq += 1
    self.digest = digest
}

PutWord(buf: mut []u8, at: int, n: u32) {
    buf[at] = Trunc[u8](n)
    buf[at + 1] = Trunc[u8](n >> 8)
    buf[at + 2] = Trunc[u8](n >> 16)
    buf[at + 3] = Trunc[u8](n >> 24)
}

Word(buf: []u8, at: int): u32 {
    return u32(buf[at]) | (u32(buf[at + 1]) << 8) | (u32(buf[at + 2]) << 16) | (u32(buf[at + 3]) << 24)
}

// The last word seals every preceding byte, including the format version.
Seal(buf: mut []u8): u32 {
    at := buf.Len() - 4
    digest := hash.Crc32c(buf[..at])
    PutWord(buf, at, digest)
    return digest
}

Sealed(buf: []u8): bool {
    at := buf.Len() - 4
    return Word(buf, at) == hash.Crc32c(buf[..at])
}

// Prepare a tentative state before touching the file. The caller may
// publish it only after the frame has been synced.
Prepare(current: Ledger, t: Transfer, frame: mut []u8): LedgerError!Ledger {
    var next := current
    try next.Apply(t, 0)
    PutWord(frame, 0, FrameMagic)
    PutWord(frame, 4, Cast[u32](next.seq))
    frame[8] = Cast[u8](t.src)
    frame[9] = Cast[u8](t.dst)
    frame[10] = 0
    frame[11] = 0
    PutWord(frame, 12, t.amount)
    PutWord(frame, 16, current.digest)
    next.digest = Seal(frame)
    return next
}

FrameValid(frame: []u8): bool {
    return frame.Len() == FrameBytes && Word(frame, 0) == FrameMagic &&
        frame[10] == 0 && frame[11] == 0 && Sealed(frame)
}

// Replay one complete frame. A partial final frame has a distinct repair
// policy in the storage layer and never reaches this function.
Replay(current: mut Ledger, frame: []u8): LedgerError!void {
    if !FrameValid(frame) {
        fail BadFrame
    }
    if Word(frame, 4) != Cast[u32](current.seq + 1) || Word(frame, 16) != current.digest {
        fail OutOfOrder
    }
    t := Transfer(src: int(frame[8]), dst: int(frame[9]), amount: Word(frame, 12))
    try current.Apply(t, Word(frame, 20))
}

Ledger.Encode(&self): [SnapshotBytes]u8 {
    var buf: [SnapshotBytes]u8 = [0; SnapshotBytes]
    PutWord(mut buf, 0, SnapshotMagic)
    PutWord(mut buf, 4, Cast[u32](self.seq))
    PutWord(mut buf, 8, self.digest)
    for i in 0..Accounts {
        PutWord(mut buf, HeaderBytes + i * 4, self.balances[i])
    }
    _ = Seal(mut buf)
    return buf
}

Decode(buf: []u8): BadSnapshot!Ledger {
    if buf.Len() != SnapshotBytes || Word(buf, 0) != SnapshotMagic || !Sealed(buf) {
        fail BadSnapshot
    }
    var ledger := Ledger.New()
    ledger.seq = int(Word(buf, 4))
    ledger.digest = Word(buf, 8)
    for i in 0..Accounts {
        ledger.balances[i] = Word(buf, HeaderBytes + i * 4)
    }
    if !ledger.Check() {
        fail BadSnapshot
    }
    if ledger.seq == 0 && !ledger.Same(&Ledger.New()) {
        fail BadSnapshot
    }
    return ledger
}
