// Why: compiling Mk shaders to signed DXIL for Direct3D 12 requires locating a
// working Microsoft DXC (paired with dxil.dll) and invoking it hermetically in
// a clean scratch directory so DXIL output is deterministic across builds and
// machines.
//
// What: DXC descriptor, DiscoverDXC(override) searching --dxc -> MK_DXC ->
// sibling ../dxc -> numeric-sorted Windows Kits 10 SDK (requiring dxil.dll) ->
// PATH, and CompileDXIL(ctx, dxc, hlslSrc, entry, profile, extraFlags) verifying
// the DXBC container magic and non-zero dxil.dll signature digest.
//
// How: uses toolchain.runBoth (scrubbed environment, childproc tracking), sets
// cmd.Dir to a fresh temp scratch directory with fixed relative input/output
// names (`shader.hlsl` -> `shader.dxil`) and `-Qstrip_debug -Qstrip_reflect`.

package toolchain

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"time"

	"mk/internal/source"
)

// DXC describes a discovered Microsoft DirectX Shader Compiler binary.
type DXC struct {
	Path     string
	Version  string
	Identity source.Hash // stable hash for KindGPU cache keying
}

// ErrNoDXC is returned by DiscoverDXC when no usable dxc executable is found.
var ErrNoDXC = errors.New("dxc not found (install Windows 10/11 SDK or set MK_DXC / --dxc)")

// DiscoverDXC locates dxc.exe (on Windows, requiring sibling dxil.dll for DXIL
// signing) in strict priority order:
//  1. explicit override (--dxc)
//  2. MK_DXC environment variable
//  3. sibling ../dxc next to the mk executable
//  4. highest numeric Windows Kits 10 SDK bin\<ver>\x64\dxc.exe
//  5. PATH lookup
func DiscoverDXC(override string) (DXC, error) {
	checkCandidate := func(p string) (DXC, bool) {
		if p == "" {
			return DXC{}, false
		}
		abs, err := filepath.Abs(p)
		if err != nil {
			return DXC{}, false
		}
		st, err := os.Stat(abs)
		if err != nil || st.IsDir() {
			return DXC{}, false
		}
		if runtime.GOOS == "windows" {
			dxil := filepath.Join(filepath.Dir(abs), "dxil.dll")
			if dst, err := os.Stat(dxil); err != nil || dst.IsDir() {
				return DXC{}, false
			}
			dxcomp := filepath.Join(filepath.Dir(abs), "dxcompiler.dll")
			if cst, err := os.Stat(dxcomp); err != nil || cst.IsDir() {
				return DXC{}, false
			}
		}
		ver := probeDXCVersion(abs)
		if ver == "" {
			return DXC{}, false
		}
		h := source.NewHasher("mk.toolchain.dxc.v2")
		h.String(ver)
		h.Uvarint(uint64(st.Size()))
		if runtime.GOOS == "windows" {
			if dst, err := os.Stat(filepath.Join(filepath.Dir(abs), "dxil.dll")); err == nil {
				h.Uvarint(uint64(dst.Size()))
			}
			if cst, err := os.Stat(filepath.Join(filepath.Dir(abs), "dxcompiler.dll")); err == nil {
				h.Uvarint(uint64(cst.Size()))
			}
		}
		return DXC{Path: abs, Version: ver, Identity: h.Sum()}, true
	}

	if override != "" {
		if d, ok := checkCandidate(override); ok {
			return d, nil
		}
		return DXC{}, fmt.Errorf("dxc at %q is not usable (missing executable, dxil.dll, or dxcompiler.dll)", override)
	}
	if env := strings.TrimSpace(os.Getenv("MK_DXC")); env != "" {
		if d, ok := checkCandidate(env); ok {
			return d, nil
		}
		return DXC{}, fmt.Errorf("MK_DXC=%q is not usable (missing executable, dxil.dll, or dxcompiler.dll)", env)
	}
	if exe, err := os.Executable(); err == nil {
		name := "dxc"
		if runtime.GOOS == "windows" {
			name = "dxc.exe"
		}
		for _, cand := range []string{
			filepath.Join(filepath.Dir(exe), name),
			filepath.Join(filepath.Dir(exe), "..", "dxc", name),
		} {
			if d, ok := checkCandidate(cand); ok {
				return d, nil
			}
		}
	}
	if runtime.GOOS == "windows" {
		for _, root := range windowsKitRoots() {
			for _, cand := range sortedKitDXCs(root) {
				if d, ok := checkCandidate(cand); ok {
					return d, nil
				}
			}
		}
	}
	if p, err := exec.LookPath("dxc"); err == nil {
		if d, ok := checkCandidate(p); ok {
			return d, nil
		}
	}
	return DXC{}, ErrNoDXC
}

func windowsKitRoots() []string {
	var roots []string
	for _, base := range []string{
		os.Getenv("ProgramFiles(x86)"),
		os.Getenv("ProgramFiles"),
		`C:\Program Files (x86)`,
		`C:\Program Files`,
	} {
		if base == "" {
			continue
		}
		dir := filepath.Join(base, "Windows Kits", "10", "bin")
		dup := false
		for _, r := range roots {
			if strings.EqualFold(r, dir) {
				dup = true
				break
			}
		}
		if !dup {
			roots = append(roots, dir)
		}
	}
	return roots
}

func sortedKitDXCs(binRoot string) []string {
	entries, err := os.ReadDir(binRoot)
	if err != nil {
		return nil
	}
	type verDir struct {
		name  string
		parts [4]int
	}
	var dirs []verDir
	for _, e := range entries {
		if !e.IsDir() {
			continue
		}
		ps := strings.Split(e.Name(), ".")
		if len(ps) < 3 {
			continue
		}
		var vd verDir
		vd.name = e.Name()
		ok := true
		for i := 0; i < len(ps) && i < 4; i++ {
			v, err := strconv.Atoi(ps[i])
			if err != nil {
				ok = false
				break
			}
			vd.parts[i] = v
		}
		if ok {
			dirs = append(dirs, vd)
		}
	}
	// Highest numeric SDK version first (e.g. 10.0.28000.0 before 10.0.26100.0).
	sort.Slice(dirs, func(i, j int) bool {
		for k := 0; k < 4; k++ {
			if dirs[i].parts[k] != dirs[j].parts[k] {
				return dirs[i].parts[k] > dirs[j].parts[k]
			}
		}
		return dirs[i].name > dirs[j].name
	})
	arch := "x64"
	if runtime.GOARCH == "arm64" {
		arch = "arm64"
	}
	out := make([]string, 0, len(dirs))
	for _, d := range dirs {
		out = append(out, filepath.Join(binRoot, d.name, arch, "dxc.exe"))
	}
	return out
}

func probeDXCVersion(path string) string {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	out, stderr, err := runBoth(ctx, "dxc", path, []string{"--version"}, "")
	if err != nil {
		return ""
	}
	s := strings.TrimSpace(string(out))
	if s == "" {
		s = strings.TrimSpace(string(stderr))
	}
	return s
}

// CompileDXIL compiles HLSL 2021 source into signed, deterministic DXIL bytes.
// It executes dxc inside an isolated scratch directory with fixed relative
// filenames so absolute paths never leak into the DXIL container.
func CompileDXIL(ctx context.Context, dxc DXC, hlslSrc, entry, profile string, extraFlags []string) ([]byte, error) {
	if dxc.Path == "" {
		return nil, ErrNoDXC
	}
	scratch, err := os.MkdirTemp("", "mk-dxc-*")
	if err != nil {
		return nil, err
	}
	defer os.RemoveAll(scratch)

	inFile := filepath.Join(scratch, "shader.hlsl")
	outFile := filepath.Join(scratch, "shader.dxil")
	if err := os.WriteFile(inFile, []byte(hlslSrc), 0o600); err != nil {
		return nil, err
	}

	args := []string{
		"-T", profile,
		"-E", entry,
		"-O3",
		"-Zpr",
		"-HV", "2021",
		"-Qstrip_debug",
		"-Qstrip_reflect",
	}
	args = append(args, extraFlags...)
	args = append(args, "-Fo", "shader.dxil", "shader.hlsl")

	if stdout, _, err := runBoth(ctx, "dxc", dxc.Path, args, scratch); err != nil {
		if te, ok := err.(*ToolError); ok {
			if te.Cancelled {
				return nil, fmt.Errorf("dxc: %w", err)
			}
			msg := strings.TrimSpace(te.Stderr)
			if msg == "" {
				msg = strings.TrimSpace(string(stdout))
			}
			if msg != "" {
				return nil, fmt.Errorf("dxc: %s", msg)
			}
		}
		return nil, err
	}
	dxil, err := os.ReadFile(outFile)
	if err != nil {
		return nil, fmt.Errorf("dxc produced no output: %w", err)
	}
	if err := VerifyDXILContainer(dxil); err != nil {
		return nil, err
	}
	return dxil, nil
}

// VerifyDXILContainer checks that b is a signed DXBC/DXIL container (magic
// "DXBC" and non-zero 16-byte hash digest at bytes [4..20] populated by dxil.dll).
func VerifyDXILContainer(b []byte) error {
	if len(b) < 32 {
		return fmt.Errorf("DXIL container too small (%d bytes)", len(b))
	}
	if !bytes.Equal(b[0:4], []byte("DXBC")) {
		return fmt.Errorf("invalid DXIL magic %q (expected DXBC)", string(b[0:4]))
	}
	allZero := true
	for _, v := range b[4:20] {
		if v != 0 {
			allZero = false
			break
		}
	}
	if allZero {
		return fmt.Errorf("DXIL container is unsigned (zero digest; check dxil.dll beside dxc.exe)")
	}
	return nil
}
