// Why: a word log may reside in an in-process buffer, a reserved arena
// with guard pages, or a shared mapping.
// What: replay using the requested storage. Read back the last state from
// a frozen region or a byte-for-byte copy of the shared page.
// How: limit writes to an aligned window. End all uses of a view before
// changing the lifetime of its backing memory.

import std.atomic
import src.host
import plat
import std.sync
import std.vm

const BankBytes = Registers * 8

align(8) struct Local {
    data: [BankBytes]u8
}

align(8) struct Transfer {
    data: [8]atomic.Atomic[u8]
}

// Copy the active register to a mailbox and back. This path also handles
// the last partial row of a bank of narrow words without reading past it.
TransferLast(data: &atomic.SharedBytes, bits: int, bank: &Bank): Disagree!void {
    box := Transfer(data: [
        atomic.Atomic[u8].New(0), atomic.Atomic[u8].New(0),
        atomic.Atomic[u8].New(0), atomic.Atomic[u8].New(0),
        atomic.Atomic[u8].New(0), atomic.Atomic[u8].New(0),
        atomic.Atomic[u8].New(0), atomic.Atomic[u8].New(0),
    ])
    dst := atomic.SharedBytes.FromAtomic(&box.data)
    width := bits / 8
    start := bank.cursor * width
    dst.Copy8(0, data, start, width)
    if Read(&dst, bits, 0) != bank.words[bank.cursor] {
        fail Disagree
    }
    for i in width..dst.Len() {
        if dst.Load8(i, atomic.Unordered) != 0 {
            fail Disagree
        }
    }
}

Replay(sys: &System, backend: str, bits: int, q: &sync.SpinQueue[Step]): Problem!Bank {
    if backend == "mirror" || backend == "pipe" || backend == "push" {
        var region := try vm.SharedRegion.New(vm.PageSize())
        defer region.Release()
        bank := try Shared(&region, bits, q)
        try Mirror(sys, backend, &region, bits, &bank)
        return bank
    }
    match backend {
        "local" {
            var storage := Zero[Local]()
            bytes := atomic.SharedBytes.FromMut(mut storage.data)
            window := bytes.Sub(0, Registers * (bits / 8))
            result := try Execute(&window, bits, q)
            try TransferLast(&window, bits, &result)
            return result
        }
        "region" { return try Reserved(bits, q) }
        "file" {
            var region := try vm.SharedRegion.New(vm.PageSize())
            defer region.Release()
            bank := try Shared(&region, bits, q)
            var record: [8 + BankBytes]u8 = [0; 8 + BankBytes]
            region.View().CopyIn(0, mut record)
            var a := try Arena.New(sys.heap)
            defer a.Free()
            restored := host.Checkpoint(&a, sys.io, &record) else fail Unavailable
            image := atomic.SharedBytes.FromMut(restored)
            data := image.Sub(8, 8 + BankBytes)
            try bank.Check(&data, bits)
            return bank
        }
        "shared" {
            var region := try vm.SharedRegion.New(vm.PageSize())
            defer region.Release()
            return try Shared(&region, bits, q)
        }
        _ { fail Invalid }
    }
}

CheckPage(info: vm.PageInfo, prot: vm.Prot): Disagree!void {
    if !info.ok || !info.committed || info.prot != prot || info.executable {
        fail Disagree
    }
}

Reserved(bits: int, q: &sync.SpinQueue[Step]): Problem!Bank {
    page := vm.PageSize()
    var region := try vm.Reserve(3 * page, page)
    defer region.Release()
    if region.Size() != 3 * page {
        fail Disagree
    }
    try region.Commit(page, page)
    if vm.QuerySupported() {
        try CheckPage(vm.QueryPage(region.Base() + Cast[uint](page)), vm.Prot.ReadWrite)
        if region.QueryPage(0).committed || region.QueryPage(2 * page).committed {
            fail Disagree
        }
    }
    data := region.AsSharedBytes(page, BankBytes)
    bank := try Execute(&data, bits, q)
    try region.Protect(page, page, vm.Prot.Read)
    if vm.QuerySupported() {
        try CheckPage(region.QueryPage(page), vm.Prot.Read)
    }
    try bank.Check(&data, bits)
    region.Decommit(page, page)
    if vm.QuerySupported() {
        info := region.QueryPage(page)
        if !info.ok || !info.reserved || info.committed {
            fail Disagree
        }
    }
    return bank
}

// Put a header before the bank so a reader can also check its width and
// count. A VolatileSlice is copied into private storage before decoding.
Shared(region: &vm.SharedRegion, bits: int, q: &sync.SpinQueue[Step]): Problem!Bank {
    mapped := region.View()
    if mapped.Len() != region.Size() || mapped.Len() < BankBytes + 8 {
        fail Disagree
    }
    header := [b'M', b'K', u8(1), Cast[u8](bits), u8(Registers), u8(0), u8(0), u8(0)]
    mapped.CopyOut(0, &header)
    bytes := region.AsSharedBytes()
    data := bytes.Sub(8, 8 + BankBytes)
    bank := try Execute(&data, bits, q)
    try ReadBack(region, bits, &bank)
    return bank
}

ReadBack(region: &vm.SharedRegion, bits: int, bank: &Bank): Disagree!void {
    mapped := region.View()
    var got: [8]u8 = [0; 8]
    mapped.CopyIn(0, mut got)
    if got[0] != b'M' || got[1] != b'K' || got[2] != 1 || got[3] != Cast[u8](bits) || got[4] != u8(Registers) {
        fail Disagree
    }
    var storage := Zero[Local]()
    part := mapped.Slice(8, BankBytes)
    part.CopyIn(0, mut storage.data)
    data := atomic.SharedBytes.FromMut(mut storage.data)
    try bank.Check(&data, bits)
}

Mirror(sys: &System, backend: str, region: &vm.SharedRegion, bits: int, bank: &Bank): Problem!void {
    var reader := try plat.Mirror(sys, backend, region)
    defer reader.Release()
    try ReadBack(&reader, bits, bank)
    if Target.os != Os.Macos {
        var peer := host.FileReader(region) else e {
            match e {
                vm.Unsupported {
                    if Target.os == Os.Windows { return }
                    fail Unavailable
                }
                _ { fail Unavailable }
            }
        }
        defer peer.Release()
        try ReadBack(&peer, bits, bank)
    }
}
