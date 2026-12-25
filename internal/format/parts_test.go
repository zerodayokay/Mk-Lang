// Why: an editor applies the parts of a layout one by one, so each has to be
// right without the others.
//
// What: TestLayoutRange (cases that once put a line in another's place) and
// TestLayoutRangeKeepsMeaning over the repository's files.
//
// How: each file is laid out badly at random, a random range is formatted, and
// the result must mean the same (expanded), parse, and be the same text
// outside the range; the whole file as the range gives Layout's output.

package format

import (
	"math/rand"
	"os"
	"strings"
	"testing"

	"mk/internal/ast"
	"mk/internal/source"
	"mk/internal/syntax"
)

// applyParts is text with ps applied.
func applyParts(text string, ps []Part) string {
	ls := strings.SplitAfter(text, "\n")
	var b strings.Builder
	at := 0
	for _, p := range ps {
		b.WriteString(strings.Join(ls[at:min(p.From, len(ls))], ""))
		b.WriteString(p.Text)
		at = min(p.To, len(ls))
	}
	return b.String() + strings.Join(ls[at:], "")
}

func TestLayoutRange(t *testing.T) {
	t.Parallel()
	guards := "A(a: bool, b: bool): int {\n    if a {\n        return 1\n    }\n    if b {\n        return 2\n    }\n    x := SomeFunction(argument_number_one_is_long, argument_number_two_is_long, argument_number_three)\n    return x\n}\n"
	joined := strings.Replace(guards, "if a {\n        return 1\n    }", "if a { return 1 }", 1)
	blanks := "A(): int {\n    x := 1\n\n\n\n\n    y := SomeVeryLongFunctionName(argument_number_one_is_long_and_longer_and_longer_and_longer, argument_two)\n    return x + y\n}\n"
	wrapped := "    y := SomeVeryLongFunctionName(\n        argument_number_one_is_long_and_longer_and_longer_and_longer,\n        argument_two,\n    )\n"
	call := strings.Split(blanks, "\n")[6] + "\n"
	for _, c := range []struct {
		name, in string
		from, to int
		want     string
	}{
		{"a line of a guard", guards, 2, 2, guards},
		{"a guard", guards, 1, 3, joined},
		{"a guard and a line of the next", guards, 1, 4, joined},
		{"the call behind blank lines", blanks, 6, 6, strings.Replace(blanks, call, wrapped, 1)},
		{"the blank lines", blanks, 2, 5, strings.Replace(blanks, "\n\n\n\n\n", "\n\n", 1)},
		{"two of the blank lines", blanks, 2, 3, blanks},
		{"the last line has no end", "A() {\n  B()\n}", 2, 2, "A() {\n  B()\n}\n"},
		{"blank lines at the end", "A() {\n  B()\n}\n\n\n", 2, 5, "A() {\n  B()\n}\n"},
		{"a comma goes with its line", "A() {\n    B(a,\n        b)\n    C( d )\n}\n", 3, 3, "A() {\n    B(a,\n        b)\n    C(d)\n}\n"},
	} {
		ps, err := LayoutRange("a.mk", []byte(c.in), c.from, c.to)
		if err != nil {
			t.Errorf("%s: %v", c.name, err)
			continue
		}
		if got := applyParts(c.in, ps); got != c.want {
			t.Errorf("%s: got\n%s\nwant\n%s", c.name, got, c.want)
		}
	}
}

// mess is text with other blanks and line breaks between its tokens.
func mess(r *rand.Rand, text string) string {
	toks, _ := syntax.Lex(0, text)
	var b strings.Builder
	prev := ast.TokEOF
	for i, tk := range toks {
		s := text[tk.Start:tk.End()]
		var next ast.TokenKind = ast.TokEOF
		if i+1 < len(toks) {
			next = toks[i+1].Kind
		}
		switch roll := r.Intn(40); {
		case tk.Kind == ast.TokWhitespace && prev != ast.TokNewline && roll < 4 && (prev == ast.TokComma || prev == ast.TokLBrace):
			s = "\n  "
		case tk.Kind == ast.TokWhitespace && roll < 6:
			s += "   "
		case tk.Kind == ast.TokNewline && roll < 2:
			s = "\n\n\n" + s
		case tk.Kind == ast.TokNewline && roll < 6 && (prev == ast.TokComma || prev == ast.TokLParen || prev == ast.TokLBrace):
			s = " "
		}
		if tk.Len > 0 {
			prev = tk.Kind
		}
		b.WriteString(s)
		if tk.Kind == ast.TokLParen && next != ast.TokRParen && r.Intn(30) == 0 {
			b.WriteString("\n")
		}
	}
	return b.String()
}

func TestLayoutRangeKeepsMeaning(t *testing.T) {
	t.Parallel()
	files, ranges, edited := 0, 0, 0
	for i, p := range mkFiles(t, "std", "kits", "Dogfoods", "tests") {
		if i%5 != 0 {
			continue
		}
		raw, err := os.ReadFile(p)
		if err != nil {
			t.Fatal(err)
		}
		text := source.Normalize(raw)
		if len(text) > 60000 {
			continue
		}
		r := rand.New(rand.NewSource(int64(i)))
		want, ok := expanded(text)
		in := mess(r, text)
		if got, okIn := expanded(in); !ok || !okIn || got != want {
			in = text // the breaks changed what it says
		}
		if !ok {
			continue
		}
		files++
		out, err := Layout(p, []byte(in))
		if err != nil {
			t.Errorf("%s: %v", p, err)
			continue
		}
		lines := strings.SplitAfter(in, "\n")
		check := func(from, to int) string {
			ps, err := LayoutRange(p, []byte(in), from, to)
			if err != nil {
				t.Errorf("%s: %v", p, err)
				return ""
			}
			got := applyParts(in, ps)
			ranges++
			if got != in {
				edited++
			}
			if e, ok := expanded(got); !ok || e != want {
				t.Errorf("%s, lines %d to %d: the result does not mean the same (parses: %v): %s", p, from, to, ok, firstDiff(want, e))
			}
			before, after := strings.Join(lines[:from], ""), strings.Join(lines[min(to+1, len(lines)):], "")
			if !strings.HasPrefix(got, before) || !strings.HasSuffix(got, after) {
				t.Errorf("%s, lines %d to %d: a line outside them changed", p, from, to)
			}
			return got
		}
		if got := check(0, len(lines)); got != string(out) {
			t.Errorf("%s: the whole file as the range is not the layout: %s", p, firstDiff(string(out), got))
		}
		for range 4 {
			from := r.Intn(len(lines))
			check(from, min(from+r.Intn(12), len(lines)-1))
		}
	}
	if files < 100 || edited < ranges/4 {
		t.Errorf("%d files, %d ranges, %d of them edited", files, ranges, edited)
	}
	t.Logf("%d files, %d ranges, %d of them edited", files, ranges, edited)
}
