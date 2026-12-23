// Why: kits/ecmaregex must match what V8 matches over UTF-16 code units, and
// its tests must check that where Node is not installed.
// What: TestEcmaregexNode_GoldenUpToDate, which runs the case corpus
// through Node and requires kits/ecmaregex/tests_node_golden.mk to hold
// Node's results (-ecmaregex-node-update rewrites it), and ecmaNodeCorpus,
// the corpus: lone surrogates, astral pairs, i/u/v case folding, sticky and
// global start indices, every-match iteration, lookbehind, named groups and
// backreferences.
// How: Node runs NodeOracleJs, read from kits/ecmaregex/tests_node.mk, so the
// golden results and the fuzz target's oracle are the same script. Patterns
// are their source text's UTF-16 units; subjects take \uXXXX for a single
// unit (a lone surrogate included). The golden file's header records the
// Node, V8 and Unicode versions; only the cases are compared, so a Node
// upgrade that keeps every result keeps the file.

package std

import (
	"bytes"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"unicode/utf16"
)

var ecmaNodeUpdate = flag.Bool("ecmaregex-node-update", false, "rewrite kits/ecmaregex/tests_node_golden.mk from node")

const ecmaNodeGoldenPath = "../kits/ecmaregex/tests_node_golden.mk"

// ecmaNodeCase is one case of the corpus.
type ecmaNodeCase struct {
	pat, subj []uint16
	flags     string
	last      int
	all       bool
}

// ecmaUnits is s as UTF-16 units, each \uXXXX in it one unit.
func ecmaUnits(s string) []uint16 {
	var out []uint16
	for len(s) > 0 {
		if strings.HasPrefix(s, `\u`) && len(s) >= 6 {
			if v, err := strconv.ParseUint(s[2:6], 16, 16); err == nil {
				out = append(out, uint16(v))
				s = s[6:]
				continue
			}
		}
		r := []rune(s)[0]
		out = append(out, utf16.Encode([]rune{r})...)
		s = s[len(string(r)):]
	}
	return out
}

// ecmaCross adds every pattern x flags x subject, at each start index
// lasts gives for the flags.
func ecmaCross(out []ecmaNodeCase, pats, flags, subjs []string, all bool, lasts func(flags string) []int) []ecmaNodeCase {
	for _, p := range pats {
		for _, f := range flags {
			for _, s := range subjs {
				for _, l := range lasts(f) {
					out = append(out, ecmaNodeCase{pat: utf16.Encode([]rune(p)), subj: ecmaUnits(s), flags: f, last: l, all: all})
				}
			}
		}
	}
	return out
}

func ecmaFrom0(string) []int { return []int{0} }

// ecmaNodeCorpus is the case corpus, in a fixed order.
func ecmaNodeCorpus() []ecmaNodeCase {
	var cs []ecmaNodeCase
	// Lone surrogates and astral pairs, with and without u and v, from
	// start indices inside and outside a pair.
	cs = ecmaCross(cs,
		[]string{`.`, `^.`, `.$`, `\uD83D`, `\uDE00`, `\uD83D\uDE00`, `\u{1F600}`, `[\uD83D\uDE00]`, `[^a]`,
			`[\uDC00-\uDFFF]`, `\b.`, `(?<=\uD83D).`, `(?<!\uD83D)\uDE00`, `😀+`},
		[]string{"", "u", "v", "g", "gu", "y", "yu"},
		[]string{`😀`, `\uD83D`, `a\uDE00\uD83Db`, `\uD83D\uD83D\uDE00`, `x😀x😀`},
		false,
		func(f string) []int {
			if strings.ContainsAny(f, "gy") {
				return []int{0, 1, 2}
			}
			return []int{0, 1}
		})
	// Every match, empty ones advancing by a unit or, under u and v, by a
	// whole pair.
	cs = ecmaCross(cs,
		[]string{``, `.`, `(?:)`, `\b`, `x*`, `\uDE00?`},
		[]string{"g", "gu", "gv", "gy", "guy"},
		[]string{`😀`, `x😀x😀`, `\uD83D\uDE00\uD83D`, `a\uDE00\uD83Db`, ``},
		true, ecmaFrom0)
	// Case-insensitive matching: simple folding under u and v, the legacy
	// uppercase orbits without them.
	cs = ecmaCross(cs,
		[]string{`ß`, `ẞ`, `k`, `\u212A`, `s`, `ſ`, `[a-z]+`, `[^a-z]`, `\w`, `\W`, `σ`, `Σ`, `ς`, `İ`, `ı`,
			`\u0390`, `ǅ`, `𐐨`, `\u2126`, `[\u{10400}-\u{10410}]`},
		[]string{"i", "iu", "iv"},
		[]string{`ẞß`, `K\u212Ak`, `ſS`, `σςΣ`, `İiı`, `\u1FD3\u0390`, `ǄǅǆDž`, `𐐀𐐨`, `\u2126ωΩ`, `Straße`},
		false, ecmaFrom0)
	// Lookbehind, matched right to left.
	cs = ecmaCross(cs,
		[]string{`(?<=a)b`, `(?<=(a+))b`, `(?<=\1(a))b`, `(?<!a)b`, `(?<=^|,)\w+`, `(?<=(\d)(\d))x`, `(?<=\b)\w`,
			`(?<=[😀])x`, `(?<=.).`, `(?<=\uD83D)\uDE00`, `(?<=(?<n>a)b)c`},
		[]string{"", "u", "i"},
		[]string{`aab ab b`, `1,23x 45x`, `😀x\uDE00x`, `baaab`, `abc`},
		false, ecmaFrom0)
	// Named groups, duplicate names and backreferences.
	cs = ecmaCross(cs,
		[]string{`(?<y>\d{4})-(?<m>\d{2})`, `(?<a>x)|(?<a>y)`, `\k<a>(?<a>b)`, `(a)\1`, `(a)?\1b`, `(?<n>.)\k<n>`,
			`\1(a)`, `(?:(a)|b)\1c`, `(.)\1`, `(?<a>.)(?<b>.)\k<b>\k<a>`, `(a*)+b\1`, `((a)|b)+`, `(?<x>[😀])\k<x>`},
		[]string{"", "i", "u", "iu"},
		[]string{`2024-12 xx`, `y x`, `bb aa`, `aab b`, `😀😀 \uD83D\uD83D`, `AaBbbA`, `abba`, `bac`, `aaab`},
		false, ecmaFrom0)
	// \k without u or v in a pattern naming no group is a plain k, the
	// rest of the escape plain text; naming one, it is a backreference.
	cs = ecmaCross(cs,
		[]string{`\k<n>`, `\k<n>\1`, `a\k`, `\k<1>`, `\k<`, `\k<n`, `\k<n>+`, `[\k]<`, `\k<n>(?<n>k)`, `(?<n>a)\k<m>`,
			`[\k](?<n>k)`, `(?<n>k)\k`, `(?<=\k<n>)(?<n>k)`},
		[]string{"", "i", "u"},
		[]string{`k<n>`, `xk<n>k<n>>`, `K<N>`, `ak<1>`, `k<k`, `k<nk`},
		false, ecmaFrom0)
	// Line terminators under m and s.
	cs = ecmaCross(cs,
		[]string{`.`, `^a$`, `a.b`, `^b`, `a$`},
		[]string{"", "m", "s", "ms", "y"},
		[]string{`a\u000Ab`, `a\u2028a`, `a\u000Db`, `\u000A`},
		false, ecmaFrom0)
	return cs
}

// ecmaNodeScript is NodeOracleJs from kits/ecmaregex/tests_node.mk.
func ecmaNodeScript(t *testing.T) string {
	t.Helper()
	b, err := os.ReadFile("../kits/ecmaregex/tests_node.mk")
	if err != nil {
		t.Fatal(err)
	}
	src := strings.ReplaceAll(string(b), "\r\n", "\n")
	_, rest, ok := strings.Cut(src, "const NodeOracleJs = \"\"\"\n")
	if !ok {
		t.Fatal("kits/ecmaregex/tests_node.mk declares no NodeOracleJs")
	}
	body, _, ok := strings.Cut(rest, "\n    \"\"\"\n")
	if !ok {
		t.Fatal("NodeOracleJs is not closed")
	}
	var out strings.Builder
	for _, l := range strings.Split(body, "\n") {
		out.WriteString(strings.TrimPrefix(l, "    ") + "\n")
	}
	if strings.Contains(out.String(), `\`) {
		t.Fatal("NodeOracleJs holds a backslash: Mk and JavaScript would read it differently")
	}
	return out.String()
}

// ecmaNodeTries is how often Node is asked for a case that runs into the
// script's time limit. The limit counts seconds of the clock, so a busy machine
// can use it up on a case that needs a millisecond. A match without an end uses
// it up every time.
const ecmaNodeTries = 5

// ecmaNodeResults runs the cases through Node: each case's group names and
// result. Only the cases that ran into the time limit are asked for again.
func ecmaNodeResults(node, script string, cs []ecmaNodeCase) (names, wants []string, err error) {
	names, wants = make([]string, len(cs)), make([]string, len(cs))
	open := make([]int, len(cs))
	for i := range open {
		open[i] = i
	}
	for range ecmaNodeTries {
		ask := make([]ecmaNodeCase, len(open))
		for k, i := range open {
			ask[k] = cs[i]
		}
		lines, err := ecmaNodeLines(node, script, ask)
		if err != nil {
			return nil, nil, err
		}
		var late []int
		for k, i := range open {
			n, w, ok := strings.Cut(lines[k], "/")
			if !ok {
				return nil, nil, fmt.Errorf("case %d: node printed %q", i, lines[k])
			}
			if w == "timeout" {
				late = append(late, i)
				continue
			}
			names[i], wants[i] = n, w
		}
		if len(late) == 0 {
			return names, wants, nil
		}
		open = late
	}
	return nil, nil, fmt.Errorf("cases %v ran into the time limit %d times", open, ecmaNodeTries)
}

// ecmaNodeLines is the line that the script prints for each case.
func ecmaNodeLines(node, script string, cs []ecmaNodeCase) ([]string, error) {
	type jcase struct {
		P    []uint16 `json:"p"`
		S    []uint16 `json:"s"`
		F    string   `json:"f"`
		Last int      `json:"last"`
		All  bool     `json:"all"`
	}
	in := make([]jcase, len(cs))
	for i, c := range cs {
		in[i] = jcase{P: c.pat, S: c.subj, F: c.flags, Last: c.last, All: c.all}
		if in[i].P == nil {
			in[i].P = []uint16{}
		}
		if in[i].S == nil {
			in[i].S = []uint16{}
		}
	}
	b, err := json.Marshal(in)
	if err != nil {
		return nil, err
	}
	cmd := exec.Command(node, "-e", script)
	cmd.Stdin = bytes.NewReader(b)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err != nil {
		return nil, fmt.Errorf("node: %w\n%s", err, stderr.String())
	}
	lines := strings.Split(strings.TrimSuffix(strings.ReplaceAll(string(out), "\r\n", "\n"), "\n"), "\n")
	if len(lines) != len(cs) {
		return nil, fmt.Errorf("node printed %d lines for %d cases", len(lines), len(cs))
	}
	return lines, nil
}

// ecmaHex is units as space-separated 4-digit hexadecimal.
func ecmaHex(units []uint16) string {
	parts := make([]string, len(units))
	for i, u := range units {
		parts[i] = fmt.Sprintf("%04X", u)
	}
	return strings.Join(parts, " ")
}

// ecmaNodeCasesText is the golden file's cases: everything after its
// header.
func ecmaNodeCasesText(cs []ecmaNodeCase, names, wants []string) string {
	var b strings.Builder
	fmt.Fprintf(&b, "const NodeCases: [%d]NodeCase = [\n", len(cs))
	for i, c := range cs {
		fmt.Fprintf(&b, "    NodeCase(pat: %q, flags: %q, subject: %q, last: %d, all: %v, names: %q, want: %q),\n",
			ecmaHex(c.pat), c.flags, ecmaHex(c.subj), c.last, c.all, names[i], wants[i])
	}
	b.WriteString("]\n")
	return b.String()
}

// ecmaNodeHeader is the golden file's header for the given Node.
func ecmaNodeHeader(version, v8, uni string) string {
	return `// Why: kits/ecmaregex's results must be checked against V8's without
// running Node.
// What: NodeCases, Node's result for every case of ecmaNodeCorpus
// (std/ecmaregex_node_test.go), in the format tests_node.mk gives.
// How: generated by TestEcmaregexNode_GoldenUpToDate with
// -ecmaregex-node-update from Node ` + version + ` (V8 ` + v8 + `, Unicode ` + uni + `)
// running NodeOracleJs; do not edit.

`
}

// TestEcmaregexNode_GoldenUpToDate runs the corpus through Node and requires
// the committed golden cases to equal Node's results.
func TestEcmaregexNode_AsksAgainAfterTimeout(t *testing.T) {
	node, err := exec.LookPath("node")
	if err != nil {
		t.Skip("node is not on PATH")
	}
	// The case at index i is late as long as more than i+1 cases are asked for,
	// so each round answers the last one only. The case with last 9 is always
	// late.
	const script = `
		const cs = JSON.parse(require('fs').readFileSync(0, 'utf8'));
		for (const [i, c] of cs.entries())
			console.log(i + 1 < cs.length || c.last === 9 ? '/timeout' : 'n' + c.last + '/w' + c.last);`
	names, wants, err := ecmaNodeResults(node, script, []ecmaNodeCase{{last: 0}, {last: 1}, {last: 2}})
	if err != nil {
		t.Fatal(err)
	}
	if got := strings.Join(names, " ") + " " + strings.Join(wants, " "); got != "n0 n1 n2 w0 w1 w2" {
		t.Errorf("got %q", got)
	}
	_, _, err = ecmaNodeResults(node, script, []ecmaNodeCase{{last: 9}, {last: 1}})
	if err == nil || !strings.Contains(err.Error(), "cases [0] ran into the time limit 5 times") {
		t.Errorf("a case that is always late: %v", err)
	}
}

func TestEcmaregexNode_GoldenUpToDate(t *testing.T) {
	node, err := exec.LookPath("node")
	if err != nil {
		t.Skip("node is not on PATH")
	}
	vb, err := exec.Command(node, "-p", "process.version + ' ' + process.versions.v8 + ' ' + process.versions.unicode").Output()
	if err != nil {
		t.Fatal(err)
	}
	ver := strings.Fields(string(vb))
	if len(ver) != 3 {
		t.Fatalf("node versions: %q", vb)
	}
	cs := ecmaNodeCorpus()
	names, wants, err := ecmaNodeResults(node, ecmaNodeScript(t), cs)
	if err != nil {
		t.Fatal(err)
	}
	body := ecmaNodeCasesText(cs, names, wants)
	path := filepath.FromSlash(ecmaNodeGoldenPath)
	if *ecmaNodeUpdate {
		if err := os.WriteFile(path, []byte(ecmaNodeHeader(ver[0], ver[1], ver[2])+body), 0o644); err != nil {
			t.Fatal(err)
		}
		t.Logf("wrote %d cases from Node %s", len(cs), ver[0])
		return
	}
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	got := strings.ReplaceAll(string(b), "\r\n", "\n")
	i := strings.Index(got, "const NodeCases:")
	if i < 0 {
		t.Fatalf("%s declares no NodeCases", ecmaNodeGoldenPath)
	}
	if got[i:] != body {
		gl, wl := strings.Split(got[i:], "\n"), strings.Split(body, "\n")
		for k := 0; k < min(len(gl), len(wl)); k++ {
			if gl[k] != wl[k] {
				t.Fatalf("%s differs from Node %s at its case line %d:\n got  %s\n want %s\nrun go test ./std -run TestEcmaregexNode_GoldenUpToDate -ecmaregex-node-update", ecmaNodeGoldenPath, ver[0], k, gl[k], wl[k])
			}
		}
		t.Fatalf("%s holds %d case lines, Node gives %d", ecmaNodeGoldenPath, len(gl), len(wl))
	}
	t.Logf("%d cases equal Node %s's results (V8 %s, Unicode %s)", len(cs), ver[0], ver[1], ver[2])
}
