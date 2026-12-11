// Why: an API change can matter at a distant match, propagation or spawn.
// What: check a local consumer before and after a dependency substitution.
// How: mount the new source at the old path dependency during resolution.
// The consumer's manifest, lock file and generated views stay untouched.
package driver

import (
	"fmt"
	"path/filepath"
)

type consumerMount struct {
	from, to string
	used     bool
}

// ConsumerImpact requires a clean baseline. The candidate report retains
// native diagnostics, source ranges, propagation and verified edit facts.
func ConsumerImpact(cfg Config, old, new string, std bool) (Result, error) {
	a, err := filepath.Abs(old)
	if err != nil {
		return Result{}, err
	}
	b, err := filepath.Abs(new)
	if err != nil {
		return Result{}, err
	}
	cfg.GenView = false
	cfg.Locked = true
	cfg.NoCache = true
	cfg.CheckInstances = true
	run := func(path string) (Result, error) {
		if std {
			cfg.StdDir = path
		} else {
			cfg.consumer = &consumerMount{from: a, to: path}
		}
		s, err := NewSession(cfg)
		if err != nil {
			return Result{}, err
		}
		r, err := s.CheckVerified()
		if err == nil && !std && !cfg.consumer.used && ExitStatus(r.Report) == 0 {
			return Result{}, fmt.Errorf("consumer has no local path dependency at %s", a)
		}
		return r, err
	}
	base, err := run(a)
	if err != nil {
		return Result{}, err
	}
	if ExitStatus(base.Report) != 0 {
		return Result{}, fmt.Errorf("consumer already fails against %s: %s", a, base.ReportJSON())
	}
	return run(b)
}
