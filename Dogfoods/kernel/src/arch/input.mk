// Why: serial input must not be lost while the kernel is busy.
//
// What: OnSerial, TakeInput and InputCounters.
//
// How: COM1 raises line 4 of the master PIC when a byte arrives, and the
// handler moves every waiting byte into a ring before the UART's 16-byte
// FIFO overflows. The ring's spin lock is taken by the handler, and by the
// kernel only with interrupts disabled, so on one CPU they never wait for
// each other.

import std.atomic

/// The vector the master PIC's line 4, COM1, arrives on.
export const SerialVector: u8 = 0x24

var Input: atomic.Spin[InputRing] = atomic.Spin[InputRing].New(Zero())

// Runs in the serial stub with interrupts disabled.
OnSerial() {
    var uart := Uart.New(Com1)
    var guard := Input.Lock()
    ring := guard.Mut()
    for b := uart.Poll() {
        ring.Push(b)
    }
    guard.Unlock()
    EndOfLegacyInterrupt()
}

/// The oldest byte the line delivered and nobody has taken, or none. Call
/// it with interrupts disabled.
export TakeInput(): ?u8 {
    var guard := Input.Lock()
    b := guard.Mut().bytes.PopFront()
    guard.Unlock()
    return b
}

/// Bytes the line delivered since boot, and how many of them were lost
/// because the ring was full. Call it with interrupts disabled.
export InputCounters(): (received: u64, dropped: u64) {
    guard := Input.Lock()
    ring := guard.Ref()
    counters := (received: ring.received, dropped: ring.dropped)
    guard.Unlock()
    return counters
}
