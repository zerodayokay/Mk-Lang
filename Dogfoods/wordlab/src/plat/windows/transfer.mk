// Why: a reader should be able to use the completed page after the
// message channel closes, with its own independent handle.
// What: transfer one local section over a private, single-use named pipe.
// How: check both endpoints against this process before any handle
// transfer. The receiver opts into pushed handles only on the owner pipe.

import std.net
import std.vm

Transfer(sys: &System, region: &vm.SharedRegion, push: bool): vm.Error!vm.SharedRegion {
    pid := net.WinCurrentPid() else fail vm.Unsupported
    io := sys.io
    var random: [16]u8 = [0; 16]
    io.Random(mut random) else fail vm.Unsupported
    var digits: [32]u8 = [0; 32]
    alphabet := b"0123456789abcdef"
    for i, byte in random {
        digits[i * 2] = alphabet[int(byte >> 4)]
        digits[i * 2 + 1] = alphabet[int(byte & 15)]
    }
    tag := str.From(&digits).Must()
    name := try sys.arena.Fmt("\\\\.\\pipe\\wordlab-{pid}-{tag}", (pid, tag))
    var listener := if push {
        net.ListenWinPipeWith(io, name, "D:P(A;;GA;;;SY)(A;;GA;;;OW)") else fail vm.Unsupported
    } else {
        net.ListenWinPipe(io, name) else fail vm.Unsupported
    }
    defer listener.Close()
    var reader := net.DialWinPipe(io, name) else fail vm.Unsupported
    defer reader.Close()
    var writer := listener.Accept(io) else fail vm.Unsupported
    defer writer.Close()
    if reader.PeerPid() != pid || writer.PeerPid() != pid {
        fail vm.Unsupported
    }
    // Request the bank with a one-byte code. Keep both endpoints alive
    // until the receiver owns the new handle.
    reader.WriteAll(io, b"B") else fail vm.Unsupported
    var buf: [1]u8 = [0; 1]
    n := writer.Read(io, mut buf) else fail vm.Unsupported
    if n != 1 || buf[0] != b'B' { fail vm.Unsupported }
    a := sys.heap.Alloc()
    var handles := try HeapList[uint].WithCapacity(a, 1)
    defer handles.Free(a)
    original := region.Handle()
    source := [original]
    if push {
        reader.TrustPushedHandles()
        writer.PushHandles(io, b"R", &source) else fail vm.Unsupported
    } else {
        writer.SendHandles(io, b"R", &source) else fail vm.Unsupported
    }
    // The frame is now in our pipe. Finish taking ownership even if the
    // enclosing task is cancelled between these calls.
    got := reader.RecvHandles(a, io.NoCancel(), mut buf, mut handles) else fail vm.Unsupported
    if got != 1 || buf[0] != b'R' || handles.Len() != 1 || handles[0] == original {
        unsafe "only duplicates received from this same process are ours to close" {
            for h in handles.Items() {
                if h != original { _ = CloseHandle(h) }
            }
        }
        fail vm.Unsupported
    }
    return try Adopt(handles[0])
}
