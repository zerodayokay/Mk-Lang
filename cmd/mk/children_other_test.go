// Why: a test that a process is over needs a hold on it.
// What: held and hold off Windows.
// How: signal 0 asks whether the process is there. Nothing keeps its number
// from being given out again, which takes far longer than a test here.

//go:build !windows

package main

import (
	"errors"
	"syscall"
	"testing"
	"time"
)

// held is the number of a process.
type held int

// hold names process pid and ends it at the end of the test.
func hold(t *testing.T, pid int) *held {
	t.Helper()
	p := held(pid)
	t.Cleanup(func() { _ = syscall.Kill(pid, syscall.SIGKILL) })
	return &p
}

// ends reports whether the process is over within d.
func (p *held) ends(d time.Duration) bool {
	if p == nil {
		return true
	}
	for end := time.Now().Add(d); ; time.Sleep(20 * time.Millisecond) {
		if errors.Is(syscall.Kill(int(*p), 0), syscall.ESRCH) {
			return true
		}
		if !time.Now().Before(end) {
			return false
		}
	}
}
