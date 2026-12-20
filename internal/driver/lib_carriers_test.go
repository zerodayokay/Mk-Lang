// Why: a timer alone lets one carrier service both calls. A library needs
// independent progress even while a foreign caller occupies a whole thread.
// What: TestLibCarriers builds shared and static libraries for a native C host.
// How: a rendezvous requires all requested carriers at once. Then one host
// thread holds a call in Mk or C and only the other can let it return. The
// context deadline is a deadlock watchdog, never a performance assertion.

package driver

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"testing"
	"time"

	"mk/internal/types"
)

// This module needs no unsafe permission. In particular both ends of the
// channel can obtain the library heap without converting a host pointer.
const carrierMk = `import std.atomic
import std.runtime
import bridge

var Entered: atomic.Atomic[u32] = atomic.Atomic[u32].New(0)
var Released: atomic.Atomic[u32] = atomic.Atomic[u32].New(0)

Spin() {
    _ = Entered.FetchAdd(1, atomic.SeqCst)
    for Released.Load(atomic.Acquire) == 0 {
    }
}

export extern Capacity(n: u32): i32 {
    io := runtime.TaskIo() else { return 1 }
    if runtime.Carriers() != int(n) { return 2 }
    scope s := io.Scope() {
        for _ in 1..int(n) {
            s.go Spin()
        }
        for Entered.Load(atomic.Acquire) != n - 1 {
        }
        Released.Store(1, atomic.Release)
    }
    Entered.Store(0, atomic.SeqCst)
    Released.Store(0, atomic.SeqCst)
    return 0
}

export extern Hold(mode: u32): u64 {
    tid := runtime.ThreadId()
    if mode == 0 {
        Spin()
    } else if mode == 1 {
        _ = bridge.Wait(1)
    } else {
        io := runtime.TaskIo() else { return 0 }
        _ = runtime.Blocking(io, mode, bridge.Wait) else { return 0 }
    }
    return tid
}

export extern Active(mode: u32): u32 {
    if mode == 0 { return Entered.Load(atomic.Acquire) }
    return bridge.Active()
}

export extern Release(mode: u32): u64 {
    if mode == 0 {
        Released.Store(1, atomic.Release)
    } else {
        bridge.Release()
    }
    return runtime.ThreadId()
}

Reply(io: Io, ch: &Chan[int], h: &Heap) {
    defer ch.Close()
    var xs := HeapList[int].New(h.Alloc())
    defer xs.Free(h.Alloc())
    local := runtime.LibraryHeap() else { return }
    xs.Push(local.Alloc(), 42) else { return }
    value := xs.Pop() else { return }
    ch.Send(io, value) else {}
}

export extern Exchange(): int {
    h := runtime.LibraryHeap() else { return -1 }
    io := runtime.TaskIo() else { return -2 }
    ch := Chan[int].New(h.Alloc(), 0) else { return -3 }
    defer ch.FreeEmpty(h.Alloc())
    var answer := -4
    scope s := io.Scope() {
        s.go Reply(io, &ch, h)
        answer = ch.Recv(io) else { return -5 }
    }
    return answer
}

// A host can keep a linear join handle between exports. A successful
// stop must not strand the worker or the host that still has to join it.
var Job: Mutex[?runtime.Joined] = Mutex[?runtime.Joined].New(none)
var Done: atomic.Atomic[u32] = atomic.Atomic[u32].New(0)
var WorkerTid: atomic.Atomic[u64] = atomic.Atomic[u64].New(0)

RecordThread() {
    h := runtime.LibraryHeap() else { return }
    var xs := HeapList[int].New(h.Alloc())
    defer xs.Free(h.Alloc())
    xs.Push(h.Alloc(), 7) else { return }
    WorkerTid.Store(runtime.ThreadId(), atomic.Release)
}

Worker(io: Io) {
    RecordThread()
    for Done.Load(atomic.Acquire) == 0 {
    }
}

export extern StartWorker(): i32 {
    io := runtime.TaskIo() else { return 1 }
    var g := Job.Lock(io) else { return 2 }
    worker := runtime.TryThread(io, Worker) else {
        g.Unlock()
        return 3
    }
    old := Replace(g.Mut(), some(worker))
    g.Unlock()
    if j := old { JoinWorker(j, io) }
    for WorkerTid.Load(atomic.Acquire) == 0 {
    }
    return 0
}

JoinWorker(j: runtime.Joined, io: Io) {
    for {
        j.Join(io.NoCancel()) else { continue }
        return
    }
}

export extern FinishWorker(): u64 {
    io := runtime.TaskIo() else { return 0 }
    Done.Store(1, atomic.Release)
    var g := Job.Lock(io) else { return 0 }
    old := Replace(g.Mut(), none)
    g.Unlock()
    j := old else { return 0 }
    JoinWorker(j, io)
    WorkerTid.Store(0, atomic.SeqCst)
    scope s := runtime.Dedicated(io).Scope() {
        s.go RecordThread()
    }
    return WorkerTid.Load(atomic.Acquire)
}
`

// The foreign call exercises the system stack too. The pool and direct
// cases use different round numbers, so neither can see an old release.
const carrierBridge = `extern CarrierWait(round: u32): u32
extern CarrierActive(): u32
extern CarrierRelease()

export Wait(round: u32): u32 {
    unsafe "the test host's linked C function takes a round number by value" {
        return CarrierWait(round)
    }
}

export Active(): u32 {
    unsafe "the linked C function reads one atomic counter" {
        return CarrierActive()
    }
}

export Release() {
    unsafe "the linked C function releases the current round" {
        CarrierRelease()
    }
}
`

const carrierC = `static unsigned entered, released;
unsigned CarrierWait(unsigned round) {
    __atomic_store_n(&entered, round, __ATOMIC_RELEASE);
    while (__atomic_load_n(&released, __ATOMIC_ACQUIRE) != round) {}
    return round;
}
unsigned CarrierActive(void) { return __atomic_load_n(&entered, __ATOMIC_ACQUIRE); }
void CarrierRelease(void) { __atomic_store_n(&released, CarrierActive(), __ATOMIC_RELEASE); }
`

const carrierHost = `#include "mlib.h"
static uint64_t held;
static unsigned mode;
#ifdef _WIN32
__declspec(dllimport) void ExitProcess(unsigned);
__declspec(dllimport) const char *GetCommandLineA(void);
__declspec(dllimport) void *CreateThread(void *, size_t, unsigned (*)(void *), void *, unsigned, void *);
__declspec(dllimport) unsigned WaitForSingleObject(void *, unsigned);
__declspec(dllimport) void *OpenThread(unsigned, int, unsigned);
__declspec(dllimport) int CloseHandle(void *);
static unsigned worker(void *p) { held = Hold(mode); return 0; }
#else
#include <pthread.h>
static void *worker(void *p) { held = Hold(mode); return 0; }
#endif

static int run(const char *args) {
    unsigned n = args[1] - '0';
    MlibMkOptions options;
    options.carriers = args[0] - '0';
    options.stack_reserve = 512*1024;
    if (mlib_mk_stop() || mlib_mk_start(&options)) return 10;
    int rc = Capacity(n);
    if (rc) return 10 + rc;
    for (mode = n == 1 ? 2 : 0; mode < 3; ++mode) {
#ifdef _WIN32
        void *h = CreateThread(0, 0, worker, 0, 0, 0);
        if (!h) return 13;
#else
        pthread_t h;
        if (pthread_create(&h, 0, worker, 0)) return 13;
#endif
        while (Active(mode) != (mode ? mode : 1)) {}
        if (mlib_mk_stop() != 1) return 14;
        if (Exchange() != 42) return 15;
        uint64_t other = Release(mode);
#ifdef _WIN32
        if (WaitForSingleObject(h, ~0u) || !CloseHandle(h)) return 16;
#else
        if (pthread_join(h, 0)) return 16;
#endif
        if (!held || !other || (mode != 2 && held == other)) return 17;
    }
    if (StartWorker() || mlib_mk_stop() != 1) return 20;
    uint64_t tid = FinishWorker();
    if (!tid) return 21;
#ifdef _WIN32
    void *dedicated = OpenThread(0x00100000, 0, (unsigned)tid);
    if (!dedicated) return 22;
#endif
    if (mlib_mk_stop() || mlib_mk_stop() || mlib_mk_start(0) != 2) return 18;
#ifdef _WIN32
    if (WaitForSingleObject(dedicated, 0) || !CloseHandle(dedicated)) return 23;
#endif
    return 0;
}
#ifdef _WIN32
void start(void) {
    const char *p = GetCommandLineA();
    while (*p) ++p;
    ExitProcess(run(p-2));
}
#else
int main(int argc, char **argv) { return argc == 2 ? run(argv[1]) : 19; }
#endif
`

func carrierProgram(t *testing.T, kind string, profile types.Profile) string {
	t.Helper()
	tools := needTools(t)
	target := hostLinux()
	if runtime.GOOS == "windows" {
		target = types.X86_64Windows
	}
	dir := t.TempDir()
	root := writeTree(t, map[string]string{
		"pkg.mk": manifest(map[string]string{"name": `"mlib"`, "bins": `[` + libBin("mlib", "app", kind, "") + `]`,
			"unsafe_modules": `["bridge"]`, "c_sources": `[pkg.CSource(path: "hold.c", flags: [])]`}),
		"app/lib.mk": carrierMk, "bridge/bridge.mk": carrierBridge, "hold.c": carrierC,
	})
	lib := buildLib(t, root, target, profile, dir)
	if runtime.GOOS == "windows" {
		k32 := filepath.Join(dir, "k32.lib")
		symbols := []string{"ExitProcess", "CreateThread", "WaitForSingleObject", "CloseHandle", "GetCommandLineA", "OpenThread"}
		if err := tools.ImportLib(context.Background(), "kernel32.dll", symbols, "x64", k32); err != nil {
			t.Fatal(err)
		}
		return clangHost(t, tools, dir, "carrier", carrierHost, filepath.Join(dir, "mlib.lib"), k32)
	}
	c := filepath.Join(dir, "carrier.c")
	if err := os.WriteFile(c, []byte(carrierHost), 0o644); err != nil {
		t.Fatal(err)
	}
	exe := filepath.Join(dir, "carrier")
	runTool(t, dir, tools.Clang, "--target="+target.LLVMTriple, "-fuse-ld=lld", "-Wall", "-Werror", "-std=c11", "-pthread", "-I"+dir, c, "-o", exe, "-Wl,-rpath,"+dir, lib)
	return exe
}

func TestLibCarriers(t *testing.T) {
	if runtime.GOOS != "linux" && (runtime.GOOS != "windows" || runtime.GOARCH != "amd64") {
		t.Skip("SKIP: native library host requires Linux or Windows x64")
	}
	for _, profile := range []types.Profile{types.Dev, types.Release} {
		for _, kind := range []string{"dynamic", "static"} {
			t.Run(profile.String()+"/"+kind, func(t *testing.T) {
				exe := carrierProgram(t, kind, profile)
				// With one carrier only the pool case can require independent progress.
				// An explicit count also has to take precedence over the environment.
				for _, tc := range []struct{ opt, env, want int }{{0, 1, 1}, {0, 2, 2}, {0, 4, 4}, {0, 8, 8}, {8, 1, 8}, {2, 8, 2}} {
					t.Run(fmt.Sprintf("option%d_env%d", tc.opt, tc.env), func(t *testing.T) {
						ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
						defer cancel()
						cmd := exec.CommandContext(ctx, exe, fmt.Sprintf("%d%d", tc.opt, tc.want))
						cmd.Dir = filepath.Dir(exe)
						cmd.Env = append(os.Environ(), fmt.Sprintf("MK_CARRIERS=%d", tc.env))
						if out, err := cmd.CombinedOutput(); err != nil {
							t.Fatalf("library host: %v (watchdog %v)\n%s", err, ctx.Err(), out)
						}
					})
				}
			})
		}
	}
}
