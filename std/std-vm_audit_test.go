// Why: post-integration VM and runtime fault-filter auditing requires verifying
// dynamic scaling past legacy 64/16 limits, 10,000 dual-view EditRange patches
// executed across 4 carriers, JIT hardware faults and unwind backtraces,
// tear-safe two-process SharedRegion synchronization and Linux F_SEAL_SHRINK
// enforcement, and compile-time SharedRegion/VolatileSlice borrow containment.
//
// What: TestVm_200CodeRegions10kEditsAndUnwind,
// TestVm_200CodeRegions10kEditsAndUnwindLinux,
// TestVm_SharedRegionTwoProcRaceAndLinuxSeal,
// TestVm_SharedRegionTwoProcLinux, TestVm_SharedRegionSafeView and
// TestVm_SharedRegionNegativeBorrows.
//
// How: builds self-contained packages under missStd/copyStd and runs native
// dev and --release binaries on Windows and WSL Linux (under MK_LINUX=1).

package std

import (
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"
)

const auditVmPkg = `const Package = pkg.Package(
    name: "vmaudit",
    bins: [pkg.Bin(name: "vmaudit", root: "app", link_script: "", cpu: "", subsystem: "console")],
    deps: [],
    c_sources: [],
    c_imports: [],
    asm_sources: [],
    targets: [],
    unsafe_modules: ["app"],
    links: [],
)
`

const codeRegions200Src = `import std.raw
import std.runtime
import std.vm

// mov eax, imm32; ret
const RetX64: [6]u8 = [0xB8, 0, 0, 0, 0, 0xC3]
// movz w0, #0; ret
const RetArm64: [8]u8 = [0x00, 0x00, 0x80, 0x52, 0xC0, 0x03, 0x5F, 0xD6]

// Win64/SysV guarded fault probe: stores 1 byte to sealed page ptr arg, then returns 0x1357.
// Win64 arg in rcx: mov byte ptr [rcx], 1 (3B); mov eax, 0x1357 (5B); ret (1B)
const FaultProbeWin64: [9]u8 = [0xC6, 0x01, 0x01, 0xB8, 0x57, 0x13, 0x00, 0x00, 0xC3]
// SysV arg in rdi:  mov byte ptr [rdi], 1 (3B); mov eax, 0x1357 (5B); ret (1B)
const FaultProbeSysV: [9]u8 = [0xC6, 0x07, 0x01, 0xB8, 0x57, 0x13, 0x00, 0x00, 0xC3]

var GuardTarget: raw.Atomic[u64] = raw.Atomic[u64].New(0)
var GuardHits: raw.Atomic[u64] = raw.Atomic[u64].New(0)
var NoiseFilterHits: raw.Atomic[u64] = raw.Atomic[u64].New(0)

WriteImmRet(w: mut []u8, v: u32) {
    if Target.arch == Arch.Arm64 {
        insn: u32 = 0x52800000 | ((v & 0xFFFF) << 5)
        w[0] = Trunc[u8](insn)
        w[1] = Trunc[u8](insn >> 8)
        w[2] = Trunc[u8](insn >> 16)
        w[3] = Trunc[u8](insn >> 24)
        for i in 4..8 {
            w[i] = RetArm64[i]
        }
        return
    }
    w[0] = RetX64[0]
    w[1] = Trunc[u8](v)
    w[2] = Trunc[u8](v >> 8)
    w[3] = Trunc[u8](v >> 16)
    w[4] = Trunc[u8](v >> 24)
    w[5] = RetX64[5]
}

CallU32(addr: uint): u32 {
    unsafe "addr points to executable flushed machine code" {
        f := raw.FnFromAddr[fn(): u32](addr)
        return f()
    }
}

CallFaultProbe(addr: uint, target: uint): u32 {
    unsafe "addr points to executable flushed probe machine code" {
        f := raw.FnFromAddr[fn(uint): u32](addr)
        return f(target)
    }
}

NoiseFilter(ctx: &runtime.FaultContext): runtime.FaultAction {
    _ = NoiseFilterHits.Add(1)
    return runtime.FaultAction.Pass
}

JitStoreFilter(ctx: &runtime.FaultContext): runtime.FaultAction {
    tgt := GuardTarget.Load()
    if ctx.Kind() != runtime.FaultKind.Access || tgt == 0 || ctx.Addr() != Trunc[uint](tgt) {
        return runtime.FaultAction.Pass
    }
    _ = GuardHits.Add(1)
    step: uint = if Target.arch == Arch.Arm64 { 4 } else { 3 }
    var d := *ctx
    d.SetPc(ctx.Pc() + step)
    return runtime.FaultAction.Resume(ctx: d)
}

CarrierExecWorker(entry: uint, expect: u32, ok_count: &raw.Atomic[u32]) {
    if CallU32(entry) == expect {
        _ = ok_count.Add(1)
    }
}

AuditPanicCb() {
    Panic("audit-jit-panic")
}

RunStress(sys: &System): vm.Error!void {
    alloc := sys.heap.Alloc()
    unsafe "CodeRegion and AddFaultFilter operations require unsafe" {
        ps := vm.PageSize()
        var regions := HeapList[vm.CodeRegion].New(alloc)
        defer {
            for regions.Len() > 0 {
                regions.Pop().Must().Release()
            }
            regions.FreeEmpty(alloc)
        }
        var filter_ids := HeapList[runtime.FilterId].New(alloc)
        defer {
            for filter_ids.Len() > 0 {
                runtime.RemoveFaultFilter(filter_ids.Pop().Must())
            }
            filter_ids.Free(alloc)
        }

        // 1. Register 200 fault filters (> 16 cap) with active target filter at slot 199.
        for _ in 0..199 {
            try filter_ids.Push(alloc, runtime.AddFaultFilter(NoiseFilter))
        }
        try filter_ids.Push(alloc, runtime.AddFaultFilter(JitStoreFilter))

        // 2. Allocate 200 CodeRegions (> 64 cap) simultaneously and initialize all 200.
        for i in 0..200 {
            var r := try vm.CodeRegion.New(ps)
            onerr r.Release()
            var w := try r.EditRange(0, ps)
            WriteImmRet(w.Bytes(), Trunc[u32](i + 1))
            w.Flush(0, 8)
            w.Done()
            if CallU32(r.Entry(0)) != Trunc[u32](i + 1) {
                r.Release()
                Panic("initial 200 CodeRegion verification failed")
            }
            try regions.Push(alloc, r)
        }

        // 3. Patch executable code 10,000 times via EditRange + Flush and run across 4 carriers.
        var ok_execs := raw.Atomic[u32].New(0)
        var dispatched: u32 = 0
        for step in 0..10_000 {
            idx := step % 200
            val := Trunc[u32](0x10000 + step)
            var r := mut regions.ItemsMut()[idx]
            var w := try (*r).EditRange(0, ps)
            WriteImmRet(w.Bytes(), val)
            w.Flush(0, 8)
            w.Done()
            entry := (*r).Entry(0)
            if (step % 100) == 0 {
                scope sc := sys.io.Scope() {
                    for _ in 0..4 {
                        sc.go CarrierExecWorker(entry, val, &ok_execs)
                        dispatched += 1
                    }
                }
            } else if CallU32(entry) != val {
                Panic("patched CodeRegion returned stale value")
            }
        }
        if ok_execs.Load() != dispatched {
            Panic("multi-carrier CodeRegion execution count mismatch")
        }

        // 4. Emit guarded fault probe inside JIT code (region 150) targeting sealed page of region 151.
        sealed_addr := regions.Items()[151].Entry(0)
        GuardTarget.Store(u64(sealed_addr))

        if Target.arch == Arch.X64 {
            var r_probe := mut regions.ItemsMut()[150]
            var wp := try (*r_probe).EditRange(0, ps)
            if Target.os == Os.Windows {
                (mut wp.Bytes()[0..9]).CopyFrom(FaultProbeWin64[..])
            } else {
                (mut wp.Bytes()[0..9]).CopyFrom(FaultProbeSysV[..])
            }
            wp.Flush(0, 9)
            wp.Done()
            res := CallFaultProbe((*r_probe).Entry(0), sealed_addr)
            if res != 0x1357 || GuardHits.Load() != 1 || NoiseFilterHits.Load() < 199 {
                Panic("fault inside JIT CodeRegion was not handled cleanly through 200th filter")
            }
        }

        // 5. Exercise RegisterUnwind + UnregisterUnwind lifecycle on region 0.
        var r0 := mut regions.ItemsMut()[0]
        var wu := try (*r0).EditRange(0, ps)
        var bu := wu.Bytes()
        if Target.os == Os.Windows && Target.arch == Arch.X64 {
            xdata: [8]u8 = [0x01, 0x04, 0x01, 0x00, 0x04, 0x42, 0x00, 0x00]
            pdata: [12]u8 = [0, 0, 0, 0, 11, 0, 0, 0, 64, 0, 0, 0]
            (mut bu[64..72]).CopyFrom(xdata[..])
            (mut bu[80..92]).CopyFrom(pdata[..])
            wu.Flush(0, 96)
            wu.Done()
            try (*r0).RegisterUnwind(80, 12)
            (*r0).UnregisterUnwind()
        } else {
            wu.Done()
        }

        // 6. Cleanly remove all 200 fault filters and verify subsequent cleanup holds.
        for filter_ids.Len() > 0 {
            runtime.RemoveFaultFilter(filter_ids.Pop().Must())
        }
        GuardTarget.Store(0)
    }
}

RunUnwindPanic(sys: &System): vm.Error!void {
    _ = sys
    unsafe "emit JIT frame + unwind metadata and panic through AuditPanicCb" {
        ps := vm.PageSize()
        var c := try vm.CodeRegion.New(ps)
        onerr c.Release()
        var w := try c.EditRange(0, ps)
        var b := w.Bytes()
        if Target.os == Os.Windows && Target.arch == Arch.X64 {
            // sub rsp, 40; call rcx; add rsp, 40; ret
            code: [11]u8 = [0x48, 0x83, 0xEC, 0x28, 0xFF, 0xD1, 0x48, 0x83, 0xC4, 0x28, 0xC3]
            xdata: [8]u8 = [0x01, 0x04, 0x01, 0x00, 0x04, 0x42, 0x00, 0x00]
            pdata: [12]u8 = [0, 0, 0, 0, 11, 0, 0, 0, 64, 0, 0, 0]
            (mut b[0..11]).CopyFrom(code[..])
            (mut b[64..72]).CopyFrom(xdata[..])
            (mut b[80..92]).CopyFrom(pdata[..])
            w.Flush(0, 96)
            w.Done()
            try c.RegisterUnwind(80, 12)
        } else if Target.arch == Arch.X64 {
            // SysV ABI: sub rsp, 24; call rdi; add rsp, 24; ret (11 bytes)
            code: [11]u8 = [0x48, 0x83, 0xEC, 0x18, 0xFF, 0xD7, 0x48, 0x83, 0xC4, 0x18, 0xC3]
            (mut b[0..11]).CopyFrom(code[..])
            // zR CIE at offset 64 (length 20 => [68..88)), FDE at 88 (length 20 => [92..112)), terminator [112..116)
            eh: [52]u8 = [
                20, 0, 0, 0, 0, 0, 0, 0,
                1, 0x7A, 0x52, 0, 1, 0x78, 16, 1,
                0x1B, 0x0C, 7, 8, 0x90, 1, 0, 0,
                20, 0, 0, 0, 28, 0, 0, 0,
                0xA0, 0xFF, 0xFF, 0xFF,
                11, 0, 0, 0,
                0,
                0x44, 0x0E, 32,
                0x46, 0x0E, 8,
                0,
                0, 0, 0, 0,
            ]
            (mut b[64..116]).CopyFrom(eh[..])
            w.Flush(0, 120)
            w.Done()
            try c.RegisterUnwind(64, 52)
        } else {
            w.Done()
            AuditPanicCb()
        }
        defer {
            c.UnregisterUnwind()
            c.Release()
        }
        f := raw.FnFromAddr[fn(fn())](c.Entry(0))
        f(AuditPanicCb)
    }
}

RunRemovedFilterFault(sys: &System): vm.Error!void {
    _ = sys
    unsafe "install and immediately remove JitStoreFilter, then fault cleanly" {
        ps := vm.PageSize()
        var c := try vm.CodeRegion.New(ps)
        onerr c.Release()
        var w := try c.EditRange(0, ps)
        if Target.os == Os.Windows {
            (mut w.Bytes()[0..9]).CopyFrom(FaultProbeWin64[..])
        } else {
            (mut w.Bytes()[0..9]).CopyFrom(FaultProbeSysV[..])
        }
        w.Flush(0, 9)
        w.Done()
        target := c.Entry(0)
        GuardTarget.Store(u64(target))
        id := runtime.AddFaultFilter(JitStoreFilter)
        runtime.RemoveFaultFilter(id)
        _ = CallFaultProbe(target, target)
        c.Release()
    }
}

export Main(sys: &System): vm.Error!void {
    if sys.args.Len() >= 2 && sys.args[1] == "--unwind-panic" {
        try RunUnwindPanic(sys)
        return
    }
    if sys.args.Len() >= 2 && sys.args[1] == "--removed-filter" {
        try RunRemovedFilterFault(sys)
        return
    }
    try RunStress(sys)
}
`

func writeCodeRegionsAuditPkg(t *testing.T, target, prof string) (string, string, string) {
	t.Helper()
	root, stdDir := missStd(t)
	dir := filepath.Join(root, "pkg")
	if err := os.MkdirAll(filepath.Join(dir, "app"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "pkg.mk"), []byte(auditVmPkg), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "app", "main.mk"), []byte(codeRegions200Src), 0o644); err != nil {
		t.Fatal(err)
	}
	exe := filepath.Join(dir, "vmaudit-"+prof)
	if strings.Contains(target, "windows") {
		exe += ".exe"
	}
	args := []string{"build", "--target", target}
	if prof == "release" {
		args = append(args, "--release")
	}
	args = append(args, "-o", exe, ".")
	if out, st := mkCmd(t, dir, stdDir, args...); st != 0 {
		if strings.Contains(out, "no usable LLVM") {
			t.Skipf("needs LLVM toolchain: %s", out)
		}
		t.Fatalf("mk build %s (%s): status %d\n%s", target, prof, st, out)
	}
	return dir, stdDir, exe
}

func checkOrderedSubstrings(t *testing.T, text string, wants []string) {
	t.Helper()
	pos := 0
	for _, w := range wants {
		idx := strings.Index(text[pos:], w)
		if idx < 0 {
			t.Fatalf("missing ordered %q after offset %d:\n%s", w, pos, text)
		}
		pos += idx + len(w)
	}
}

func TestVm_200CodeRegions10kEditsAndUnwind(t *testing.T) {
	target := "x86_64-windows"
	if runtime.GOOS != "windows" {
		target = "x86_64-linux"
	}
	for _, prof := range []string{"dev", "release"} {
		t.Run(prof, func(t *testing.T) {
			_, _, exe := writeCodeRegionsAuditPkg(t, target, prof)
			r := runNativeWithEnv(t, exe, []string{"MK_CARRIERS=4"})
			if r.code != 0 {
				t.Fatalf("%s stress exit %d\nstdout:\n%s\nstderr:\n%s", prof, r.code, r.stdout, r.stderr)
			}
			ru := runNative(t, exe, "", "--unwind-panic")
			if ru.code != 101 {
				t.Fatalf("%s --unwind-panic exit %d (want 101)\nstderr:\n%s", prof, ru.code, ru.stderr)
			}
			checkOrderedSubstrings(t, ru.stderr, []string{"panic: audit-jit-panic", "backtrace:", "AuditPanicCb", "0x", "Main"})

			rr := runNative(t, exe, "", "--removed-filter")
			if rr.code != 101 || !strings.Contains(rr.stderr, "fault in a code region") {
				t.Fatalf("%s --removed-filter exit %d (want 101 fault in a code region)\nstderr:\n%s", prof, rr.code, rr.stderr)
			}
		})
	}
}

func TestVm_200CodeRegions10kEditsAndUnwindLinux(t *testing.T) {
	linuxGate(t)
	dir, _, exe := writeCodeRegionsAuditPkg(t, "x86_64-linux", "dev")
	script := linuxScratchSh(
		"cp '"+rtsWSLPath(exe)+"' \"$MK_LINUX_TMP/vm\" && chmod +x \"$MK_LINUX_TMP/vm\" && "+
			"MK_CARRIERS=4 \"$MK_LINUX_TMP/vm\" && echo 'STRESS_OK' && "+
			"(\"$MK_LINUX_TMP/vm\" --unwind-panic 2>&1 || echo \"UNW_EXIT=$?\") && "+
			"(\"$MK_LINUX_TMP/vm\" --removed-filter 2>&1 || echo \"REM_EXIT=$?\")",
	) + "echo \"DONE=$s\"; exit \"$s\"\n"
	out := linuxRunScript(t, dir, "run_vm200.sh", script, 180*time.Second)
	checkOrderedSubstrings(t, out, []string{
		"STRESS_OK",
		"panic: audit-jit-panic",
		"backtrace:",
		"AuditPanicCb",
		"0x",
		"Main",
		"UNW_EXIT=101",
		"fault in a code region",
		"REM_EXIT=101",
		"DONE=0",
	})
}

const shmRaceWinSrc = `import std.net
import std.proc
import std.raw
import std.vm

const WordMask: u64 = 0xA5A5_5A5A

PipeForPid(buf: mut [64]u8, pid: u32): str from buf {
    pre := "\\\\.\\pipe\\mk-audit-shm-".AsBytes()
    (mut buf[0..pre.Len()]).CopyFrom(pre)
    var idx := pre.Len()
    var d: [16]u8 = [0; 16]
    var n := 0
    var x := u64(pid)
    for {
        d[n] = Trunc[u8](48 + (x % 10))
        n += 1
        x = x / 10
        if x == 0 { break }
    }
    for i in 0..n {
        buf[idx] = d[n - 1 - i]
        idx += 1
    }
    return str.From(buf[0..idx]).Must()
}

CheckNoTear(v: vm.VolatileSlice) {
    unsafe "CopyIn reads tear-safe aligned 8-byte words via AtomicCopy" {
        var snap: [64]u8 = [0; 64]
        v.CopyIn(0, mut snap[..])
        for wi in 0..8 {
            w := raw.ReadUnaligned(raw.PtrCast[u8, u64](raw.Offset(raw.Data(snap[..]), wi * 8)))
            hi := w >> 32
            lo := w & 0xFFFF_FFFF
            if lo != (hi ^ WordMask) {
                Panic("VolatileSlice.CopyIn observed half-word tearing")
            }
        }
    }
}

WriteStamp(v: vm.VolatileSlice, seq: u64) {
    unsafe "CopyOut writes tear-safe aligned 8-byte words via AtomicCopy" {
        var pkt: [64]u8 = [0; 64]
        w := (seq << 32) | ((seq & 0xFFFF_FFFF) ^ WordMask)
        for wi in 0..8 {
            raw.WriteUnaligned(raw.PtrCast[u8, u64](raw.Offset(raw.Data(pkt[..]), wi * 8)), w)
        }
        v.CopyOut(0, pkt[..])
    }
}

export Main(sys: &System) {
    if sys.args.Len() >= 3 && sys.args[1] == "--child" {
        var pipe := net.DialWinPipe(sys.io, sys.args[2]).Must()
        defer pipe.Close()
        var hs := HeapList[uint].New(sys.heap.Alloc())
        defer hs.Free(sys.heap.Alloc())
        var tag: [8]u8 = [0; 8]
        n := pipe.RecvHandles(sys.heap.Alloc(), sys.io, mut tag[..], mut hs).Must()
        if n != 3 || hs.Len() != 1 { Panic("bad shm handle msg") }
        unsafe "adopted DuplicateHandle region" {
            var r := vm.SharedRegion.FromHandle(hs[0]).Must()
            defer r.Release()
            v := r.View()
            pipe.WriteAll(sys.io, "go".AsBytes()).Must()
            for _ in 0..30_000 {
                CheckNoTear(v)
            }
        }
        pipe.WriteAll(sys.io, "ok".AsBytes()).Must()
        return
    }
    unsafe "parent allocates SharedRegion and mutates concurrently with reader child" {
        var r := vm.SharedRegion.New(vm.PageSize()).Must()
        defer r.Release()
        WriteStamp(r.View(), 1)
        pid := net.WinCurrentPid().Must()
        var nbuf: [64]u8 = [0; 64]
        pname := PipeForPid(mut nbuf, pid)
        var srv := net.ListenWinPipe(sys.io, pname).Must()
        defer srv.Close()
        cmd_args: [3]str = [sys.args[0], "--child", pname]
        var cmd := proc.DefaultCommand
        cmd.args = cmd_args[..]
        (child: child, stdin: sin, stdout: sout, stderr: serr) := proc.Spawn(sys.arena, sys.io, &cmd).Must()
        if p := sin { p.Close() }
        if p := sout { p.Close() }
        if p := serr { p.Close() }
        var pipe := srv.Accept(sys.io).Must()
        defer pipe.Close()
        hs: [1]uint = [r.Handle()]
        pipe.SendHandles(sys.io, "shm".AsBytes(), hs[..]).Must()
        var ack: [4]u8 = [0; 4]
        if pipe.Read(sys.io, mut ack[..]).Must() != 2 { Panic("child go ack failed") }
        v := r.View()
        for seq in 2..30_002 {
            WriteStamp(v, Trunc[u64](seq))
        }
        if pipe.Read(sys.io, mut ack[..]).Must() != 2 { Panic("child done ack failed") }
        st := child.Wait(sys.io).Must()
        if st.code.Must() != 0 { Panic("child non-zero exit") }
    }
}
`

const shmRaceLinuxSrc = `import std.fs
import std.linux
import std.net
import std.proc
import std.raw
import std.vm

const WordMask: u64 = 0xA5A5_5A5A

CheckNoTear(v: vm.VolatileSlice) {
    unsafe "CopyIn reads tear-safe aligned 8-byte words via AtomicCopy" {
        var snap: [64]u8 = [0; 64]
        v.CopyIn(0, mut snap[..])
        for wi in 0..8 {
            w := raw.ReadUnaligned(raw.PtrCast[u8, u64](raw.Offset(raw.Data(snap[..]), wi * 8)))
            hi := w >> 32
            lo := w & 0xFFFF_FFFF
            if lo != (hi ^ WordMask) {
                Panic("Linux VolatileSlice.CopyIn observed half-word tearing")
            }
        }
    }
}

WriteStamp(v: vm.VolatileSlice, seq: u64) {
    unsafe "CopyOut writes tear-safe aligned 8-byte words via AtomicCopy" {
        var pkt: [64]u8 = [0; 64]
        w := (seq << 32) | ((seq & 0xFFFF_FFFF) ^ WordMask)
        for wi in 0..8 {
            raw.WriteUnaligned(raw.PtrCast[u8, u64](raw.Offset(raw.Data(pkt[..]), wi * 8)), w)
        }
        v.CopyOut(0, pkt[..])
    }
}

TestSealEnforcement(sys: &System): bool {
    _ = sys
    unsafe "tests F_SEAL_SHRINK enforcement using unsealed vs shrink-sealed memfd" {
        ps := vm.PageSize()
        mname: [12]u8 = [b'm', b'k', b'-', b'u', b'n', b's', b'e', b'a', b'l', b'e', b'd', 0]
        mc := linux.Syscall2(linux.Nrs.memfd_create, raw.Addr(raw.Data(mname[..])), 2)
        if mc.errno != 0 { Panic("memfd_create failed") }
        fd := mc.r
        ft := linux.Syscall2(linux.Nrs.ftruncate, fd, Trunc[uint](ps))
        if ft.errno != 0 {
            _ = linux.Syscall1(linux.Nrs.close, fd)
            Panic("ftruncate failed")
        }
        // Unsealed memfd MUST be rejected by FromHandle!
        var ok_unsealed := CheckUnsealedRejected(fd)
        if !ok_unsealed {
            Panic("FromHandle unexpectedly accepted memfd without F_SEAL_SHRINK")
        }
        // Apply F_ADD_SEALS (1033) + F_SEAL_SHRINK (2) and adopt cleanly.
        fs_seal := linux.Syscall3(linux.Nrs.fcntl, fd, 1033, 2)
        if fs_seal.errno != 0 {
            _ = linux.Syscall1(linux.Nrs.close, fd)
            Panic("F_ADD_SEALS F_SEAL_SHRINK failed")
        }
        var ok := vm.SharedRegion.FromHandle(fd).Must()
        ok.Release()
        return true
    }
}

CheckUnsealedRejected(fd: uint): bool {
    unsafe "tests FromHandle rejects unsealed memfd cleanly" {
        var r := vm.SharedRegion.FromHandle(fd) else {
            return true
        }
        r.Release()
        return false
    }
}

export Main(sys: &System) {
    if sys.args.Len() >= 3 && sys.args[1] == "--child" {
        var sock := net.DialUnix(sys.io, sys.args[2]).Must()
        defer sock.Close()
        var hs := HeapList[net.Passed].New(sys.heap.Alloc())
        defer {
            for hs.Len() > 0 { hs.Pop().Must().Close() }
            hs.FreeEmpty(sys.heap.Alloc())
        }
        var tag: [8]u8 = [0; 8]
        n := sock.RecvHandles(sys.heap.Alloc(), sys.io, mut tag[..], mut hs).Must()
        if n != 3 || hs.Len() != 1 { Panic("child RecvHandles mismatch") }
        passed := hs.Pop().Must()
        match passed {
            .File(f: shm_file) {
                defer shm_file.Abandon()
                unsafe "SharedRegion.FromFile duplicates SCM_RIGHTS memfd" {
                    var r := vm.SharedRegion.FromFile(&shm_file).Must()
                    defer r.Release()
                    v := r.View()
                    sock.WriteAll(sys.io, "go".AsBytes()).Must()
                    for _ in 0..30_000 {
                        CheckNoTear(v)
                    }
                }
            }
            .Stream(s: s) {
                s.Close()
                Panic("expected File handle over Unix socket")
            }
            .Listener(l: l) {
                l.Close()
                Panic("expected File handle over Unix socket")
            }
            _ {
                Panic("unexpected Passed kind")
            }
        }
        sock.WriteAll(sys.io, "ok".AsBytes()).Must()
        return
    }

    _ = TestSealEnforcement(sys)

    spath := "./audit-shm.sock"
    _ = fs.Remove(sys.io, spath) else {}
    var srv := net.ListenUnix(sys.io, spath).Must()
    defer srv.Close()
    defer { _ = fs.Remove(sys.io, spath) else {} }

    unsafe "parent creates sealed SharedRegion and races CopyOut against child CopyIn" {
        var r := vm.SharedRegion.New(vm.PageSize()).Must()
        defer r.Release()
        WriteStamp(r.View(), 1)
        var shm_f := r.AsFile().Must()
        defer shm_f.Abandon()

        cmd_args: [3]str = [sys.args[0], "--child", spath]
        var cmd := proc.DefaultCommand
        cmd.args = cmd_args[..]
        (child: child, stdin: sin, stdout: sout, stderr: serr) := proc.Spawn(sys.arena, sys.io, &cmd).Must()
        if p := sin { p.Close() }
        if p := sout { p.Close() }
        if p := serr { p.Close() }

        var sock := srv.Accept(sys.io).Must()
        defer sock.Close()
        var ps_arr: [1]net.Pass = [net.Pass.File(f: &shm_f)]
        sock.SendHandles(sys.io, "shm".AsBytes(), ps_arr[..]).Must()
        var ack: [4]u8 = [0; 4]
        if sock.Read(sys.io, mut ack[..]).Must() != 2 { Panic("child go ack failed") }
        v := r.View()
        for seq in 2..30_002 {
            WriteStamp(v, Trunc[u64](seq))
        }
        if sock.Read(sys.io, mut ack[..]).Must() != 2 { Panic("child ok ack failed") }
        st := child.Wait(sys.io).Must()
        if st.code.Must() != 0 { Panic("child non-zero exit") }
    }
}
`

func TestVm_SharedRegionTwoProcRaceAndLinuxSeal(t *testing.T) {
	if runtime.GOOS != "windows" {
		t.Skip("Windows WinPipe two-process SharedRegion race runs on Windows")
	}
	root, stdDir := missStd(t)
	dir := filepath.Join(root, "pkg")
	if err := os.MkdirAll(filepath.Join(dir, "app"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "pkg.mk"), []byte(auditVmPkg), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "app", "main.mk"), []byte(shmRaceWinSrc), 0o644); err != nil {
		t.Fatal(err)
	}
	if out, st := mkCmd(t, dir, stdDir, "run", "."); st != 0 {
		t.Fatalf("Win64 2-proc SharedRegion concurrent race failed (%d):\n%s", st, out)
	}
}

func TestVm_SharedRegionTwoProcLinux(t *testing.T) {
	linuxGate(t)
	root, stdDir := missStd(t)
	dir := filepath.Join(root, "pkg")
	if err := os.MkdirAll(filepath.Join(dir, "app"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "pkg.mk"), []byte(auditVmPkg), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "app", "main.mk"), []byte(shmRaceLinuxSrc), 0o644); err != nil {
		t.Fatal(err)
	}
	exe := filepath.Join(dir, "shmlinux")
	if out, st := mkCmd(t, dir, stdDir, "build", "--target", "x86_64-linux", "--release", "-o", exe, "."); st != 0 {
		t.Fatalf("mk build linux shm (%d):\n%s", st, out)
	}
	script := linuxScratchSh("cp '"+rtsWSLPath(exe)+"' \"$MK_LINUX_TMP/s\" && chmod +x \"$MK_LINUX_TMP/s\" && cd \"$MK_LINUX_TMP\" && ./s") +
		"echo \"SHM_EXIT=$s\"; exit \"$s\"\n"
	out := linuxRunScript(t, dir, "run_shm.sh", script, 120*time.Second)
	if !strings.Contains(out, "SHM_EXIT=0") {
		t.Fatalf("Linux SharedRegion F_SEAL_SHRINK + 2-proc race failed:\n%s", out)
	}
}

// Anonymous mappings and their bounded copy operations are safe. Check
// them in a package with no module authorized to write an unsafe block.
func TestVm_SharedRegionSafeView(t *testing.T) {
	root, stdDir := missStd(t)
	pkg := strings.Replace(auditVmPkg, `unsafe_modules: ["app"]`, "unsafe_modules: []", 1)
	if err := os.WriteFile(filepath.Join(root, "pkg.mk"), []byte(pkg), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(root, "app"), 0o755); err != nil {
		t.Fatal(err)
	}
	const src = `import std.vm

export Main(sys: &System): vm.Error!void {
    region := try vm.SharedRegion.New(vm.PageSize())
    defer region.Release()
    window := region.View()
    var buf: [4]u8 = [0; 4]
    window.CopyIn(0, mut buf[..])
    window.CopyOut(4, buf[..])
}
`
	if err := os.WriteFile(filepath.Join(root, "app", "main.mk"), []byte(src), 0o644); err != nil {
		t.Fatal(err)
	}
	if out, st := mkCmd(t, root, stdDir, "check", "."); st != 0 {
		t.Fatalf("shared view: status %d\n%s", st, out)
	}
}

func TestVm_SharedRegionNegativeBorrows(t *testing.T) {
	root, stdDir := missStd(t)
	if err := os.WriteFile(filepath.Join(root, "pkg.mk"), []byte(auditVmPkg), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(root, "app"), 0o755); err != nil {
		t.Fatal(err)
	}
	cases := []struct {
		name string
		src  string
		want string
	}{
		{
			name: "return_volatile_slice_outlives_region",
			src: `import std.vm

BadView(): vm.Error!vm.VolatileSlice {
    unsafe "shared view escape" {
        var r := try vm.SharedRegion.New(vm.PageSize())
        defer r.Release()
        return r.View()
    }
}

export Main(sys: &System) { _ = sys }
`,
			want: "E05",
		},
		{
			name: "store_byte_slice_from_volatile_rejected",
			src: `import std.vm

BadBytes(v: vm.VolatileSlice): []u8 {
    return v[0..4]
}

export Main(sys: &System) { _ = sys }
`,
			want: "E",
		},
		{
			name: "handle_adoption_needs_unsafe",
			src: `import std.vm

Adopt(handle: uint): vm.Error!vm.SharedRegion {
    return vm.SharedRegion.FromHandle(handle)
}

export Main(sys: &System) { _ = sys }
`,
			want: "E1101",
		},
		{
			name: "forget_shared_region_release",
			src: `import std.vm

export Main(sys: &System): vm.Error!void {
    unsafe "leak SharedRegion" {
        _ = try vm.SharedRegion.New(vm.PageSize())
    }
}
`,
			want: "E0402",
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if err := os.WriteFile(filepath.Join(root, "app", "main.mk"), []byte(tc.src), 0o644); err != nil {
				t.Fatal(err)
			}
			out, st := mkCmd(t, root, stdDir, "check", ".")
			if st == 0 || !strings.Contains(out, tc.want) {
				t.Fatalf("case %s: status %d, want error %q\n%s", tc.name, st, tc.want, out)
			}
		})
	}
}
