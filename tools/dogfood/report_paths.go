// Why: a host-only run, a failed query or an incomplete build must leave
// the last complete two-target report available.
// What: select a destination for coverage and protect it from JSON output.
// How: compare both the requested folder and the repository's folder,
// including aliases. Save incomplete evidence in the work directory.

package main

import (
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
)

func sameOutput(a, b string) bool {
	if a == "" || b == "" {
		return false
	}
	x, xe := os.Stat(a)
	y, ye := os.Stat(b)
	if xe == nil && ye == nil {
		return os.SameFile(x, y)
	}
	// The file may not exist yet. Its parent can still be a directory alias.
	resolve := func(p string) string {
		p, err := filepath.Abs(p)
		if err != nil {
			return ""
		}
		if dir, err := filepath.EvalSymlinks(filepath.Dir(p)); err == nil {
			p = filepath.Join(dir, filepath.Base(p))
		}
		return p
	}
	p, q := resolve(a), resolve(b)
	return p != "" && (p == q || runtime.GOOS == "windows" && strings.EqualFold(p, q))
}

func (h *harness) fullReport(path string) bool {
	return sameOutput(path, filepath.Join(h.root, "Dogfoods", "COVERAGE.md")) || sameOutput(path, filepath.Join(h.dir, "COVERAGE.md"))
}

func (h *harness) coveragePath(requested string) (string, error) {
	if requested == "" {
		requested = filepath.Join(h.dir, "COVERAGE.md")
		if h.partial != "" {
			requested = filepath.Join(h.work, "dogfood", "only", h.partial+"-COVERAGE.md")
		}
	}
	if sameOutput(requested, h.jsonOut) || h.fullReport(h.jsonOut) {
		return "", fmt.Errorf("choose a separate -json path outside the coverage report")
	}
	if h.fullReport(requested) && (h.partial != "" || !sameOutput(requested, filepath.Join(h.dir, "COVERAGE.md"))) {
		return "", fmt.Errorf("the full coverage report requires its whole folder and both hosted targets, choose another -coverage path")
	}
	return requested, nil
}

// Missing coverage is useful information. Failure to collect it is a
// different outcome. Individual cases may legitimately skip on one host.
func (h *harness) incompleteCoverage(sum *CoverSummary) string {
	switch {
	case len(sum.RefErrors) > 0 || len(sum.ExemptErrors) > 0:
		return "unresolved references or exemptions"
	case len(h.rep.Dogfoods) == 0:
		return "no hosted programs"
	}
	for _, d := range h.rep.Dogfoods {
		if len(d.Problems) > 0 || len(d.Runs) == 0 {
			return d.Name + " has no complete run"
		}
		for _, r := range d.Runs {
			if r.Status != "pass" || r.Pass == 0 {
				return d.Name + " on " + r.Target + " did not pass"
			}
		}
	}
	return ""
}
