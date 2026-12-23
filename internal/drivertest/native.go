// Why: integration tests need to build and run target executables.
// What: LLVM discovery, build and execution helpers, and the WSL guard.
// How: use a host runner or gated WSL, bound subprocesses, and serialize
// WSL executions within the test process.

package drivertest

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"

	"mk/internal/childproc"
	"mk/internal/driver"
	"mk/internal/toolchain"
	"mk/internal/types"
)

// NotRun skips a test that cannot run here. Under MK_GATE=1 it fails the
// test instead so required coverage cannot be skipped.
func NotRun(t testing.TB, format string, args ...any) {
	t.Helper()
	if os.Getenv("MK_GATE") == "1" {
		t.Fatalf("MK_GATE=1, not run: "+format, args...)
		return
	}
	t.Skipf(format, args...)
}

// LinuxOff is the skip reason when WSL execution is disabled.
const LinuxOff = "MK_LINUX=1 not set"

// LinuxRun reports whether MK_LINUX=1 permits starting wsl.exe.
func LinuxRun() bool { return os.Getenv("MK_LINUX") == "1" }

// WSLGuard panics when wsl.exe is about to start without MK_LINUX=1 or
// without the WSL lock. MK_WSL_UNLOCKED_OK=1 explicitly waives the lock.
func WSLGuard() {
	wslGuard(os.Getenv)
}

func wslGuard(getenv func(string) string) {
	if getenv("MK_LINUX") != "1" {
		panic("wsl.exe started without MK_LINUX=1; the leaf must skip with " + LinuxOff)
	}
	if getenv("MK_WSL_LOCKED") != "1" && getenv("MK_WSL_UNLOCKED_OK") != "1" {
		panic("wsl.exe started with MK_LINUX=1 outside the WSL lock (MK_WSL_LOCKED is not 1): run under pwsh -NoProfile -File tools/wsl-lock.ps1, or set MK_WSL_UNLOCKED_OK=1")
	}
}

var (
	needToolsOnce sync.Once
	needToolsVal  *toolchain.Tools
	needToolsErr  error
)

// NeedTools returns the LLVM tools, discovered once per test process, or
// stops the test with NotRun when no usable tools are found.
func NeedTools(t *testing.T) *toolchain.Tools {
	t.Helper()
	needToolsOnce.Do(func() {
		needToolsVal, needToolsErr = toolchain.Discover(toolchain.Options{})
	})
	if needToolsErr != nil {
		NotRun(t, "no LLVM: %v (the gate fails on this skip)", needToolsErr)
	}
	return needToolsVal
}

// Runner returns the argv prefix for target's executables on this host,
// or stops the test if they cannot run.
func Runner(t *testing.T, target types.Target) []string {
	t.Helper()
	triple := target.LLVMTriple
	if runtime.GOOS == "windows" && runtime.GOARCH == "amd64" &&
		toolchain.OSOf(triple) == "linux" && toolchain.ArchOf(triple) == "amd64" && !LinuxRun() {
		t.Skip(LinuxOff)
	}
	prefix, ok := toolchain.Runner(triple)
	if !ok {
		NotRun(t, "no runner for %s on %s (the gate fails on this skip)", target.Name, runtime.GOOS)
	}
	if len(prefix) > 0 {
		WSLGuard()
		// A cold WSL start can take longer than a test allows. Bound
		// it and let later tests reuse the warm-up result.
		warmOnce.Do(func() {
			ctx, cancel := context.WithTimeout(context.Background(), runnerWarmup)
			defer cancel()
			if err := childproc.Run(exec.CommandContext(ctx, prefix[0], append(prefix[1:], "true")...)); ctx.Err() != nil {
				warmErr = fmt.Sprintf("the runner %q did not answer `true` within %v (%v)", prefix, runnerWarmup, err)
			}
		})
		if warmErr != "" {
			NotRun(t, "%s", warmErr)
		}
	}
	return prefix
}

const runnerWarmup = 90 * time.Second

var (
	warmOnce sync.Once
	warmErr  string
	wslMu    sync.Mutex
)

// RunExe runs exe with stdin and returns stdout, stderr and the status.
func RunExe(t *testing.T, target types.Target, exe string, stdin string, args ...string) (string, string, int) {
	t.Helper()
	return runExe(t, Runner(t, target), os.Getenv, exe, stdin, args...)
}

func runExe(t *testing.T, prefix []string, getenv func(string) string, exe string, stdin string, args ...string) (string, string, int) {
	t.Helper()
	if len(prefix) > 0 {
		wslMu.Lock()
		defer wslMu.Unlock()
	}
	argv := append(append([]string(nil), prefix...), toolchain.HostPathFor(prefix, exe))
	argv = append(argv, args...)
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, argv[0], argv[1:]...)
	var o, e bytes.Buffer
	cmd.Stdin, cmd.Stdout, cmd.Stderr = strings.NewReader(stdin), &o, &e
	if len(prefix) > 0 {
		wslGuard(getenv)
	}
	err := childproc.Run(cmd)
	code := 0
	if err != nil {
		var ee *exec.ExitError
		if !errors.As(err, &ee) {
			t.Fatalf("%q: %v", argv, err)
		}
		code = ee.ExitCode()
	}
	return o.String(), e.String(), code
}

// BuildProgram builds one file with the embedded std for target and prof
// into dir and returns the executable's path.
func BuildProgram(t *testing.T, file string, target types.Target, prof types.Profile, dir string) string {
	t.Helper()
	tools := NeedTools(t)
	s, err := driver.NewSession(driver.Config{Root: file, Target: target, Profile: prof, Tools: tools})
	if err != nil {
		t.Fatal(err)
	}
	out := filepath.Join(dir, strings.TrimSuffix(filepath.Base(file), ".mk")+driver.ExeSuffix(target))
	r, paths, err := s.Build(out)
	if err != nil {
		t.Fatal(err)
	}
	if len(r.Report.Diags) > 0 || len(paths) != 1 {
		t.Fatalf("build %s %s %v: %d paths\n%s", file, target.Name, prof, len(paths), r.Report.Text(r.Sources))
	}
	return paths[0]
}
