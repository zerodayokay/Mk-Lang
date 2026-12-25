// Why: an HTTP/3 peer can keep a connection busy for free with frames and
// streams the session reads and drops: frames on the control stream after
// SETTINGS, unknown frames and empty DATA on request streams,
// unidirectional streams of an unknown type or ended before their type, and
// interim heads (RFC 9114 10.5).
//
// What: FrameBudget, FrameRefill, MaxInterim, and Session.ChargeFrame.
//
// How: each session holds one h2.Bucket under state_mu; ChargeFrame takes a
// token for every such frame or stream and fails the connection with
// H3_EXCESSIVE_LOAD when the bucket is empty. The bucket refills over time,
// so a peer's periodic keep-alive frames never exhaust it.

import std.http.h2
import std.time

/// Initial capacity of a session's budget for frames and streams it reads
/// and drops.
export const FrameBudget: int = 1000

/// Refill rate per second of FrameBudget.
export const FrameRefill: int = 100

/// Maximum interim 1xx heads Exchange.Head takes before the final head.
export const MaxInterim: int = 5

// NewFrameBucket is a full frame budget refilling from now.
NewFrameBucket(now: time.Instant): h2.Bucket {
    return h2.Bucket.New(FrameBudget, FrameRefill, now)
}

// ChargeFrame takes one token from the session's frame budget and fails the
// connection with H3_EXCESSIVE_LOAD when none is left.
Session.ChargeFrame(&self, io: Io): Violation!void {
    now := time.Now(io)
    var g := self.state_mu.Lock(io.NoCancel()).Must()
    ok := g.Mut().frames.Take(now)
    g.Unlock()
    if !ok { fail self.RecordFatal(io, H3ExcessiveLoad) }
}
