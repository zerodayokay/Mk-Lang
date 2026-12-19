// Why: deterministic budgets belong in development runs, independent
// of the machine's timing and scheduling.
// What: stdprofile resources builds, executes, checks and records one run.
// How: use a fresh directory, run release and instrumented builds with
// the same inputs and require matching readings before saving a report.

package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"maps"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"time"
)

const (
	workload        = "tools/stdprofile/workload"
	profileFile     = "entries.mkprof"
	resourceVersion = 1
)

var releaseFlags = []string{"--release", "--pgo", "off", "-j", "2"}
var countFlags = []string{"--release", "--pgo-gen", "-j", "2"}

type buildInfo struct {
	Captured     string    `json:"captured"`
	Revision     string    `json:"revision"`
	Host         string    `json:"host"`
	Machine      string    `json:"machine"`
	Compiler     string    `json:"compiler"`
	CompilerSHA  string    `json:"compiler_sha256"`
	HarnessSHA   string    `json:"workload_sha256"`
	Flags        []string  `json:"release_flags"`
	Instrumented []string  `json:"instrumented_flags"`
	Carriers     int       `json:"carriers"`
	BinarySHA    string    `json:"binary_sha256"`
	OutputSHA    string    `json:"output_sha256"`
	Binary       int64     `json:"binary_bytes"`
	CountBinary  int64     `json:"instrumented_bytes"`
	ProfileSHA   string    `json:"profile_sha256"`
	Inspection   inventory `json:"inspection"`
}

type resourceReport struct {
	Version int       `json:"version"`
	Build   buildInfo `json:"build"`
	Rows    readings  `json:"rows"`
	Limits  readings  `json:"limits"`
	Over    []excess  `json:"over"`
}

func fileHash(path string) (string, error) {
	f, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer f.Close()
	h := sha256.New()
	if _, err = io.Copy(h, f); err != nil {
		return "", err
	}
	return fmt.Sprintf("%x", h.Sum(nil)), nil
}

// The workload is one flat package. Include the manifest and each
// source name, so a different driver cannot look like the same input.
func workloadHash(dir string) (string, error) {
	names, err := os.ReadDir(dir)
	if err != nil {
		return "", err
	}
	h := sha256.New()
	for _, e := range names {
		if !strings.HasSuffix(e.Name(), ".mk") {
			continue
		}
		digest, err := fileHash(filepath.Join(dir, e.Name()))
		if err != nil {
			return "", err
		}
		fmt.Fprintf(h, "%s\x00%s\n", e.Name(), digest)
	}
	return fmt.Sprintf("%x", h.Sum(nil)), nil
}

func sourceRevision(root string) string {
	head, err := exec.Command("git", "-C", root, "rev-parse", "HEAD").Output()
	if err != nil {
		return "unavailable"
	}
	revision := strings.TrimSpace(string(head))
	status, err := exec.Command("git", "-C", root, "status", "--porcelain", "--", "std", "kits", "tools/stdprofile").Output()
	if err != nil {
		return revision + " (source status unknown)"
	}
	if len(status) > 0 {
		return revision + " (local changes)"
	}
	return revision
}

type runner struct{ root, dir, mk string }

func (r runner) capture(file, command string, args ...string) ([]byte, error) {
	cmd := exec.Command(command, args...)
	cmd.Dir = r.root
	cmd.Env = append(os.Environ(), "MK_STD="+filepath.Join(r.root, "std"), "MK_KITS="+filepath.Join(r.root, "kits"),
		"MK_CARRIERS=1", "MK_PROFILE_DIR="+r.dir)
	return capture(cmd, filepath.Join(r.dir, file))
}

func capture(cmd *exec.Cmd, path string) ([]byte, error) {
	var diag bytes.Buffer
	cmd.Stderr = &diag
	b, err := cmd.Output()
	if e := os.WriteFile(path, b, 0600); e != nil {
		return nil, e
	}
	if diag.Len() > 0 {
		if e := os.WriteFile(path+".err", diag.Bytes(), 0600); e != nil {
			return nil, e
		}
	}
	if err != nil {
		return nil, fmt.Errorf("%s: %w: %s", path, err, strings.TrimSpace(diag.String()))
	}
	return b, nil
}

func (r runner) binary(label string) string {
	bin := filepath.Join(r.dir, label)
	if runtime.GOOS == "windows" {
		bin += ".exe"
	}
	return bin
}

func (r runner) measure(label string, flags []string) (readings, int64, error) {
	bin := r.binary(label)
	args := append([]string{"build"}, flags...)
	args = append(args, "-o", bin, workload)
	if _, err := r.capture(label+".build", r.mk, args...); err != nil {
		return nil, 0, err
	}
	stat, err := os.Stat(bin)
	if err != nil {
		return nil, 0, err
	}
	b, err := r.capture(label+".txt", bin)
	if err != nil {
		return nil, 0, err
	}
	rows, err := parseReadings(string(b))
	return rows, stat.Size(), err
}

func (r runner) collect(build *buildInfo, limits readings) (readings, []excess, error) {
	var err error
	build.CompilerSHA, err = fileHash(r.mk)
	if err != nil {
		return nil, nil, err
	}
	build.HarnessSHA, err = workloadHash(filepath.Join(r.root, workload))
	if err != nil {
		return nil, nil, err
	}
	b, err := r.capture("version.txt", r.mk, "version")
	if err != nil {
		return nil, nil, err
	}
	build.Compiler, _, _ = strings.Cut(strings.TrimSpace(string(b)), "\n")
	build.Compiler = strings.TrimSpace(build.Compiler)
	if build.Compiler == "" {
		return nil, nil, fmt.Errorf("empty compiler version")
	}
	rows, size, err := r.measure("release", build.Flags)
	if err != nil {
		return nil, nil, err
	}
	build.Binary = size
	build.BinarySHA, err = fileHash(r.binary("release"))
	if err != nil {
		return nil, nil, err
	}
	build.OutputSHA, err = fileHash(filepath.Join(r.dir, "release.txt"))
	if err != nil {
		return nil, nil, err
	}
	over, err := checkReadings(rows, limits)
	if err != nil {
		return nil, nil, err
	}
	counted, size, err := r.measure("instrumented", build.Instrumented)
	if err != nil {
		return nil, nil, err
	}
	build.CountBinary = size
	if !maps.EqualFunc(rows, counted, maps.Equal) {
		return nil, nil, fmt.Errorf("instrumented readings differ from release, compare the two text files")
	}
	profiles, err := os.ReadDir(r.dir)
	if err != nil {
		return nil, nil, err
	}
	var found string
	for _, p := range profiles {
		if strings.HasSuffix(p.Name(), ".mkprof") {
			if found != "" {
				return nil, nil, fmt.Errorf("multiple instrumented profiles")
			}
			found = p.Name()
		}
	}
	if found == "" {
		return nil, nil, fmt.Errorf("missing instrumented profile")
	}
	dest := filepath.Join(r.dir, profileFile)
	if err := os.Rename(filepath.Join(r.dir, found), dest); err != nil {
		return nil, nil, err
	}
	build.ProfileSHA, err = fileHash(dest)
	if err != nil {
		return nil, nil, err
	}
	b, err = r.capture("inspect.json", r.mk, "inspect", "*", "--root", workload, "--release", "--pgo", "off", "--json", "-j", "2")
	if err != nil {
		return nil, nil, err
	}
	build.Inspection, err = summarizeInspection(b)
	if err != nil {
		return nil, nil, err
	}
	return rows, over, nil
}

func freshDir(name string) (string, error) {
	if name == "" {
		return "", fmt.Errorf("-out must name a new directory")
	}
	dir, err := filepath.Abs(name)
	if err != nil {
		return "", err
	}
	if err = os.Mkdir(dir, 0700); err != nil {
		return "", err
	}
	return dir, nil
}

func dumpJSON(path string, value any) error {
	b, err := json.MarshalIndent(value, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(path, append(b, '\n'), 0600)
}

func resourceCmd(args []string, w, errw io.Writer) int {
	fs := flag.NewFlagSet("stdprofile resources", flag.ContinueOnError)
	fs.SetOutput(errw)
	mk := fs.String("mk", "", "path to the Mk compiler built from this checkout")
	out := fs.String("out", "", "fresh directory outside the checkout")
	machine := fs.String("machine", "unspecified", "machine and OS description for the report")
	path := fs.String("limits", "", "alternative limits file with the same workload and fields")
	if err := fs.Parse(args); err != nil {
		if err == flag.ErrHelp {
			return 0
		}
		return 2
	}
	if fs.NArg() != 0 || *mk == "" || *out == "" {
		fs.Usage()
		return 2
	}
	fail := func(err error) int { fmt.Fprintln(errw, err); return 2 }
	root, err := os.Getwd()
	if err != nil {
		return fail(err)
	}
	compiler, err := filepath.Abs(*mk)
	if err != nil {
		return fail(err)
	}
	var override string
	if *path != "" {
		b, err := os.ReadFile(*path)
		if err != nil {
			return fail(err)
		}
		if len(b) == 0 {
			return fail(fmt.Errorf("empty limits file"))
		}
		override = string(b)
	}
	limits, err := parseLimits(override)
	if err != nil {
		return fail(err)
	}
	dir, err := freshDir(*out)
	if err != nil {
		return fail(err)
	}
	r := runner{root, dir, compiler}
	run := resourceReport{Version: resourceVersion, Limits: limits, Build: buildInfo{
		Captured: time.Now().UTC().Format(time.RFC3339Nano),
		Revision: sourceRevision(root), Host: runtime.GOOS + "/" + runtime.GOARCH, Machine: *machine,
		Carriers: 1, Flags: releaseFlags, Instrumented: countFlags,
	}}
	run.Rows, run.Over, err = r.collect(&run.Build, limits)
	if err != nil {
		return fail(err)
	}
	symbols, err := loadSymbols(dir, run.Build, "mk.std.")
	if err != nil {
		return fail(err)
	}
	entries := report{Prefix: "mk.std.", Profile: profileFile}
	entries.compare(symbols, nil)
	if err := dumpJSON(filepath.Join(dir, "entries.json"), &entries); err != nil {
		return fail(err)
	}
	md, err := run.markdown(&entries)
	if err != nil {
		return fail(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "report.md"), md, 0600); err != nil {
		return fail(err)
	}
	if err := dumpJSON(filepath.Join(dir, "report.json"), &run); err != nil {
		return fail(err)
	}
	if _, err := w.Write(md); err != nil {
		return fail(err)
	}
	if len(run.Over) > 0 {
		return 1
	}
	return 0
}
