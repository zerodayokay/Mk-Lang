// Why: how solve picks the blocks it runs again must not change a verdict or
// a settled block entry; a digest pins both, independent of the solver.
// What: stateDump (the block entries of a run checker, by content),
// solveDigest and TestSolvePinned.
// How: checks every solve shape and every generated body, plain and with
// summary inference, and hashes the diagnostics (code, anchor, message,
// facts, fixes) and the block entries of the run that made them, compared
// with the digests the checker gave when they were pinned.

package borrow

import (
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"strings"
	"testing"
)

// stateDump renders every block entry of c by content: per root, the init
// bits and the elements of every set. The root count leaves out the pool of
// value slots, which no block entry holds anything in.
func stateDump(c *checker) string {
	var sb strings.Builder
	fmt.Fprintf(&sb, "roots %d loans %d\n", c.values, len(c.loans))
	set := func(name string, s setID) {
		if s != emptySet {
			fmt.Fprintf(&sb, " %s%v", name, c.sets.get(s))
		}
	}
	for b, st := range c.entries {
		if st == nil {
			continue
		}
		fmt.Fprintf(&sb, "b%d:", b)
		for r := range c.roots {
			e := st.get(rootID(r))
			if e == (entry{}) {
				continue
			}
			fmt.Fprintf(&sb, " r%d{%d", r, e.init)
			set("h", e.held)
			set("m", e.moved)
			set("c", e.changed)
			set("o", e.on)
			set("s", e.sh)
			set("t", e.stored)
			set("v", e.cover)
			for i, f := range c.sets.fieldSets(e.fv) {
				set(fmt.Sprintf("f%d", i), f)
			}
			sb.WriteString("}")
		}
		sb.WriteString("\n")
	}
	return sb.String()
}

// solveDigest checks m as Check does, plain and with summary inference,
// and writes the diagnostics and the block entries of the last run to h.
func solveDigest(h *strings.Builder, m *mb) {
	for _, infer := range []bool{false, true} {
		env := m.k.env(m.sig)
		env.InferBoundary = infer
		c := newChecker(m.b, env)
		r := c.run()
		if c.remnant {
			c = newChecker(m.b, env)
			c.whole = true
			r = c.run()
		}
		for _, d := range r.Diags {
			fmt.Fprintf(h, "%v@%d %s %v %v\n", d.Code, spanOf(d.At), d.Message, d.Facts, d.Fixes)
		}
		h.WriteString(stateDump(c))
	}
}

func sha(s string) string {
	x := sha256.Sum256([]byte(s))
	return hex.EncodeToString(x[:8])
}

// TestSolvePinned: the verdicts and settled block entries of the solve
// shapes and of the generated bodies are the pinned ones.
func TestSolvePinned(t *testing.T) {
	t.Parallel()
	pins := map[string]string{}
	for _, sh := range solveShapes {
		var h strings.Builder
		k := newKit(t)
		m := sh.build(k)
		m.validate(t)
		solveDigest(&h, m)
		pins[sh.name] = sha(h.String())
	}
	var h strings.Builder
	for _, data := range scaleSeeds(t) {
		k := newKit(t)
		m := genBody(k, data)
		if m.b.Validate(k.mirEnv(m.sig)) != nil {
			continue
		}
		solveDigest(&h, m)
	}
	pins["generated"] = sha(h.String())
	for name, want := range solvePins {
		if got := pins[name]; got != want {
			t.Errorf("%s: digest %s, pinned %s", name, got, want)
		}
	}
	if len(pins) != len(solvePins) {
		t.Errorf("%d digests, %d pinned: %v", len(pins), len(solvePins), pins)
	}
}

// solvePins are the digests TestSolvePinned compares with.
var solvePins = map[string]string{
	"arena read":           "5f7a5c45d7176654",
	"arena read, write":    "0049adaf68296fdd",
	"arena read x4":        "ee9cdba239aba4a3",
	"arena walk":           "af8330a9e57f7a62",
	"arena walk x3":        "0f39bb572f2bc840",
	"flow index":           "c5913ff1ebddfa23",
	"flow index, write":    "67c93f9b60dbb3e4",
	"flow grows":           "949ced37d2d3a98b",
	"flow grows, write x2": "5f6399b29ef78a1d",
	"flow walk":            "ebf86124560a6ffa",
	"flow walk x3":         "54c3eed1ecb80769",
	"generated":            "148da4e7cada152c",

	"inferred flow grows":                "79cb84520b44dbca",
	"inferred flow grows, write x2":      "c6b38916c8b1f6e0",
	"into flow grows":                    "7f4d29ac825d738c",
	"into flow grows, write x2":          "c88476d6e91e2221",
	"inferred into flow grows":           "4ad3004d5308062c",
	"inferred into flow grows, write x2": "7007fbfbfdc454ae",
}
