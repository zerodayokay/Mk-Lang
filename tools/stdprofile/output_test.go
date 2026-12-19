// Why: a truncated report or a disappeared symbol can hide a regression.
// What: TestProfileComplete, TestProfileMarkdown and TestProfileWriteFailure.
// How: compare overlapping profiles, select one row and force write errors.

package main

import (
	"errors"
	"io"
	"strings"
	"testing"
)

func TestProfileComplete(t *testing.T) {
	a := fixture(t, record("mk.std.a", 1), record("mk.std.b", 2))
	b := fixture(t, record("mk.std.b", 3), record("mk.std.c", 4))
	invoke(t, 0, "-base", a, b)
	invoke(t, 2, "-strict", "-base", a, b)
	invoke(t, 2, "-strict", b)
	invoke(t, 1, "-prefix", "mk.std.b", "-strict", "-base", a, "-max-extra", "0", b)
	invoke(t, 0, "-strict", "-base", a, "-max-extra", "0", a)
	invoke(t, 2, "-max-extra=", "-base", a, b)
}

func TestProfileMarkdown(t *testing.T) {
	// Profile keys may be arbitrary UTF-8. Keep each entry on a single line.
	const odd = "mk.std.a|<X>\n**b**[shown](local.md)~~del~~_i_'&\""
	before := fixture(t, record(odd, 2), record("mk.std.b", 1), record("mk.std.z", 17))
	now := fixture(t, record(odd, 5), record("mk.std.b", 3), record("mk.std.c", 0))
	out := invoke(t, 1, "-base", before, "-max-extra", "1", "-top", "1", "-markdown", now)
	if !strings.Contains(out, "2 matched, 2 incomparable, 2 over budget") ||
		!strings.Contains(out, "mk.std.a&#124;&lt;X&gt;&#92;n&#42;&#42;b&#42;&#42;&#91;shown&#93;(local.md)&#126;&#126;del&#126;&#126;&#95;i&#95;&#39;&amp;&#92;&#34;") ||
		!strings.Contains(out, "| 3 | 1 | 2 | over |") ||
		strings.Contains(out, "mk.std.z") {
		t.Fatal(out)
	}
	out = invoke(t, 0, "-base", before, "-top", "0", "-markdown", now)
	if !strings.Contains(out, "| 0 | - | - | added |") || !strings.Contains(out, "| - | 17 | - | removed |") {
		t.Fatal(out)
	}
	invoke(t, 2, "-json", "-markdown", now)
}

type failedOutput struct{}

func (failedOutput) Write([]byte) (int, error) { return 0, errors.New("write failed") }

func TestProfileWriteFailure(t *testing.T) {
	p := fixture(t, record("mk.std.a", 1))
	for _, args := range [][]string{{p}, {"-json", p}, {"-markdown", p}} {
		if code := run(args, failedOutput{}, io.Discard); code != 2 {
			t.Errorf("write failure with %v: exit %d, want 2", args, code)
		}
	}
}
