// Why: a frame WinPipe.SendHandles writes names copies staged in the
// sender's own table, and each staged copy must be closed exactly once:
// by the peer's take when it claims the frame, or by the sender when the
// peer never will. A number the peer closed can be reused at once, so the
// sender never closes a staged number it has not won the frame's claim
// token for.
//
// What: WinSent, the sender's record of frames whose token it has not seen
// claimed, and SentNew, SentSweep, SentAdd, SentSettle and SentFinish.
//
// How: one record per frame holds the private token handle, the token's
// staged copy and the staged handle numbers; at most SentMaxFrames records
// and SentMaxHandles numbers, the oldest record given up first. A record
// with a private token of 0 is a token the sender won back while the peer
// could still read the frame: its staged copy stays open until the peer
// is gone, so the number the frame names never comes to name another
// handle the peer could take.

import std.core
import std.sys

const SentMaxFrames: int = 16
const SentMaxHandles: int = 128

// WinSent lists, oldest first, the frames SendHandles wrote whose claim
// token the sender has not seen taken.
struct WinSent {
    n: int
    // The sender's private handle to each frame's token; 0 once the
    // sender holds the claim itself.
    p: [16]uint
    // The token's copy staged for the peer, named by the frame.
    t: [16]uint
    // How many staged handles each frame named, stored in h in order.
    k: [16]int
    hn: int
    h: [128]uint
}

// SentNew is the empty record.
SentNew(): WinSent {
    return Zero[WinSent]()
}

// SentDrop removes record i without closing anything.
SentDrop(s: mut WinSent, i: int) {
    var off := 0
    for j in 0..i {
        off += s.k[j]
    }
    kk := s.k[i]
    for j in off..s.hn - kk {
        s.h[j] = s.h[j + kk]
    }
    s.hn -= kk
    for j in i..s.n - 1 {
        s.p[j] = s.p[j + 1]
        s.t[j] = s.t[j + 1]
        s.k[j] = s.k[j + 1]
    }
    s.n -= 1
}

// SentSweep forgets every frame whose token the peer claimed: its staged
// copies are the peer's to close, so only the private token is closed.
SentSweep(s: mut WinSent) {
    var i := 0
    for i < s.n {
        if s.p[i] != 0 && sys.WinClaimTaken(s.p[i]) {
            sys.WinCloseHandle(s.p[i])
            SentDrop(s, i)
        } else {
            i += 1
        }
    }
}

// SentAdd records a frame of token p, its staged copy t and the staged
// handles hs, first giving up the oldest records (closing only their
// private tokens, so their staged copies stay for the peer) until it fits.
SentAdd(s: mut WinSent, p: uint, t: uint, hs: []uint) {
    for s.n == SentMaxFrames || s.hn + hs.Len() > SentMaxHandles {
        sys.WinCloseHandle(s.p[0])
        SentDrop(s, 0)
    }
    s.p[s.n] = p
    s.t[s.n] = t
    s.k[s.n] = hs.Len()
    s.n += 1
    for h in hs {
        s.h[s.hn] = h
        s.hn += 1
    }
}

// SentSettle handles a frame whose write failed. When no byte of it left,
// the peer never sees it: every staged copy and the token are closed.
// Otherwise the sender claims the token: when it wins, the staged handles
// are closed and the token's staged copy is kept in s (the peer may still
// read the frame and must find that number naming a claimed token); when
// the peer won, the frame is the peer's.
SentSettle(s: mut WinSent, p: uint, t: uint, hs: []uint, wrote: bool) {
    if !wrote {
        for h in hs {
            sys.WinCloseHandle(h)
        }
        sys.WinCloseHandle(t)
        sys.WinCloseHandle(p)
        return
    }
    won := sys.WinClaim(p).err == core.SysErr.None
    sys.WinCloseHandle(p)
    if won {
        for h in hs {
            sys.WinCloseHandle(h)
        }
        SentAdd(s, 0, t, hs[0..0])
    }
}

// SentFinish releases every record when the pipe closes. When the peer
// is gone, nothing can take a staged copy any more: the sender claims
// each open token and, winning, closes that frame's staged copies, and
// closes each token it already held. Otherwise the frames stay for the
// peer and only the private tokens are closed.
SentFinish(s: mut WinSent, gone: bool) {
    var off := 0
    for i in 0..s.n {
        kk := s.k[i]
        if gone {
            if s.p[i] == 0 {
                sys.WinCloseHandle(s.t[i])
            } else if sys.WinClaim(s.p[i]).err == core.SysErr.None {
                for j in off..off + kk {
                    sys.WinCloseHandle(s.h[j])
                }
                sys.WinCloseHandle(s.t[i])
            }
        }
        sys.WinCloseHandle(s.p[i])
        off += kk
    }
    s.n = 0
    s.hn = 0
}
