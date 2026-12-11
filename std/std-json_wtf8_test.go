// Why: ECMAScript's JSON.parse keeps a \u escape of a lone surrogate, and
// its JSON.stringify writes one back as \uXXXX; std.json's WTF-8 mode
// (ParseDomWtf8, DomValueWtf8) must do the same, while ParseDom stays strict
// UTF-8.
// What: TestSTDJSON_Wtf8Surrogates (every lone and paired surrogate shape,
// pinned against node's JSON.parse and JSON.stringify), TestSTDJSON_Wtf8Corpus
// (random documents against a Go model, and the strict corpus, on which
// both modes must agree), TestSTDJSON_Wtf8JSONTestSuite,
// TestSTDJSON_Wtf8FormatBuilt and TestSTDJSON_Wtf8Accessors.
// How: one native driver, built dev, release and with the native backend,
// prints per record the strict outcome, the WTF-8 outcome, the hex of every
// decoded string and key, and whether Format, ParseDomWtf8 and Format again is
// a fixed point; the Go side computes each line from node's vectors or
// from the model (jwUnits, jwWtf8, jwQuote).

package std

import (
	"encoding/hex"
	"fmt"
	"math/rand/v2"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"unicode/utf16"
	"unicode/utf8"
)

// jsonWtf8Driver reads records as lines of lower-case hex, each record
// ended by a line "." (stdin read by lines, which the native backend
// builds), and prints, per record,
// "S <strict>\tW <wtf8>": each outcome is "syntax <offset>", "depth
// <offset>" or "other"; a strict success is "ok <Format>", a WTF-8 success
// "ok <Format>\t<strings>\t<rt>", where <strings> is " s:<hex>" per string
// and " k:<hex>" per key in document order, and <rt> is "rt" when Format,
// ParseDomWtf8 and Format again give the same text and the same strings
// ("rtdiff" otherwise, "fmtdiff" when Print's {v} differs from Format).
// A record that is not UTF-8 prints "utf8".
const jsonWtf8Driver = `import std.json

export Main(sys: &System): json.Error|ReadError|WriteError!void {
    var inp := sys.Stdin()
    var out := sys.Stdout()
    var cur := List[u8].New(sys.arena)
    for {
        l := try inp.Line(sys.arena)
        h := l else {
            break
        }
        hb := h.AsBytes()
        if hb.Len() > 0 && hb[0] != 0x2E {
            for k in 0..hb.Len() / 2 {
                try cur.Push((Nibble(hb[2 * k]) << 4) | Nibble(hb[2 * k + 1]))
            }
            continue
        }
        rec := cur.Done()[..]
        cur = List[u8].New(sys.arena)
        match str.From(rec) {
            ok(text) {
                try out.Str("S ")
                match json.ParseDom(sys.arena, text) {
                    ok(v) {
                        try out.Str("ok ")
                        try v.Format(mut out)
                    }
                    err(json.Syntax(offset)) {
                        try Print(mut out, "syntax {offset}", (offset: offset))
                    }
                    err(json.Depth(offset)) {
                        try Print(mut out, "depth {offset}", (offset: offset))
                    }
                    err(_) {
                        try out.Str("other")
                    }
                }
                try out.Str("\tW ")
                match json.ParseDomWtf8(sys.arena, text) {
                    ok(v) {
                        try Wtf8Case(sys.arena, mut out, &v)
                    }
                    err(json.Syntax(offset)) {
                        try Print(mut out, "syntax {offset}", (offset: offset))
                    }
                    err(json.Depth(offset)) {
                        try Print(mut out, "depth {offset}", (offset: offset))
                    }
                    err(_) {
                        try out.Str("other")
                    }
                }
                try out.Str("\n")
            }
            err(_) {
                try out.Str("utf8\n")
            }
        }
    }
}

Wtf8Case(a: &Arena, out: mut Writer, v: &json.DomValueWtf8): json.Error|WriteError!void {
    var t := Text.New(a)
    var w := t.Writer()
    try v.Format(mut w)
    f := t.Done()
    var p := Text.New(a)
    var pw := p.Writer()
    try Print(mut pw, "{v}", (v: v))
    pf := p.Done()
    var s1 := Text.New(a)
    var sw1 := s1.Writer()
    try Strs(mut sw1, v)
    ss := s1.Done()
    try out.Str("ok ")
    try out.Str(f)
    try out.Str("\t")
    try out.Str(ss)
    if pf != f {
        try out.Str("\tfmtdiff")
        return
    }
    v2 := try json.ParseDomWtf8(a, f)
    var t2 := Text.New(a)
    var w2 := t2.Writer()
    try v2.Format(mut w2)
    f2 := t2.Done()
    var s2 := Text.New(a)
    var sw2 := s2.Writer()
    try Strs(mut sw2, &v2)
    ss2 := s2.Done()
    if f2 == f && ss2 == ss {
        try out.Str("\trt")
    } else {
        try out.Str("\trtdiff")
    }
}

Strs(out: mut Writer, v: &json.DomValueWtf8): WriteError!void {
    match v {
        .Text(s) {
            try out.Str(" s:")
            try Hex(out, s.AsBytes())
        }
        .Array(items) {
            xs := items.Items()
            for k in 0..xs.Len() {
                try Strs(out, &xs[k])
            }
        }
        .Object(members) {
            ms := members.Items()
            for k in 0..ms.Len() {
                try out.Str(" k:")
                try Hex(out, ms[k].key.AsBytes())
                try Strs(out, &ms[k].value)
            }
        }
        _ {}
    }
}

Hex(out: mut Writer, b: []u8): WriteError!void {
    for c in b {
        var u: [2]u8 = [HexD(c >> 4), HexD(c & 0xF)]
        try out.Bytes(u[..])
    }
}

HexD(d: u8): u8 {
    return if d < 10 { 0x30 +% d } else { 0x57 +% d }
}

Nibble(c: u8): u8 {
    return if c <= 0x39 { c - 0x30 } else { c - 0x57 }
}
`

// jwVector is one input with node's verdict: JSON.stringify(JSON.parse(in))
// and the UTF-16 units of every string ("s:" units) and key ("k:" units),
// in document order; or, for an input node refuses, the WTF-8 mode's
// error ("syntax <offset>"), whose offset is the first byte that cannot
// continue the text: in "\ud800\uZZZZ" that is the second backslash, since
// the first escape is a lone surrogate on its own.
type jwVector struct {
	in        string
	stringify string
	units     []string
	fault     string
}

// jwVectors were generated with node 26: JSON.parse, then JSON.stringify
// (the well-formed one, which writes a lone surrogate as a lower-case
// \uXXXX escape) and charCodeAt over every string and key.
var jwVectors = []jwVector{
	{in: `"\ud800"`, stringify: `"\ud800"`, units: []string{"s:d800"}},
	{in: `"\udc00"`, stringify: `"\udc00"`, units: []string{"s:dc00"}},
	{in: `"\ud83d\ude00"`, stringify: `"😀"`, units: []string{"s:d83d de00"}},
	{in: `"\ude00\ud83d"`, stringify: `"\ude00\ud83d"`, units: []string{"s:de00 d83d"}},
	{in: `"\ud83d\ud83d\ude00"`, stringify: `"\ud83d😀"`, units: []string{"s:d83d d83d de00"}},
	{in: `"\ud83d\ude00\ude00"`, stringify: `"😀\ude00"`, units: []string{"s:d83d de00 de00"}},
	{in: `"\ud800\u0041"`, stringify: `"\ud800A"`, units: []string{"s:d800 0041"}},
	{in: `"\ud800A"`, stringify: `"\ud800A"`, units: []string{"s:d800 0041"}},
	{in: `"\ud800é"`, stringify: `"\ud800é"`, units: []string{"s:d800 00e9"}},
	{in: `"\ud800€"`, stringify: `"\ud800€"`, units: []string{"s:d800 20ac"}},
	{in: `"\ud800😀"`, stringify: `"\ud800😀"`, units: []string{"s:d800 d83d de00"}},
	{in: `"😀\udc00"`, stringify: `"😀\udc00"`, units: []string{"s:d83d de00 dc00"}},
	{in: `"\uD7FF\uE000"`, stringify: "\"\ud7ff\ue000\"", units: []string{"s:d7ff e000"}},
	{in: `"\uDBFF\uDFFF"`, stringify: "\"\U0010FFFF\"", units: []string{"s:dbff dfff"}},
	{in: `"\uDBFF"`, stringify: `"\udbff"`, units: []string{"s:dbff"}},
	{in: `"\uDFFF"`, stringify: `"\udfff"`, units: []string{"s:dfff"}},
	{in: `"\uD800\uDBFF"`, stringify: `"\ud800\udbff"`, units: []string{"s:d800 dbff"}},
	{in: `"\uDC00\uDC00"`, stringify: `"\udc00\udc00"`, units: []string{"s:dc00 dc00"}},
	{in: `"\uD800\n"`, stringify: `"\ud800\n"`, units: []string{"s:d800 000a"}},
	{in: `"\uD800\\"`, stringify: `"\ud800\\"`, units: []string{"s:d800 005c"}},
	{in: `"\uD800\""`, stringify: `"\ud800\""`, units: []string{"s:d800 0022"}},
	{in: `"a\uDaBcb\uDdEfc"`, stringify: `"a\udabcb\uddefc"`, units: []string{"s:0061 dabc 0062 ddef 0063"}},
	{in: `{"\ud800":1}`, stringify: `{"\ud800":1}`, units: []string{"k:d800"}},
	{in: `{"\udc00\ud800":["\ud800"]}`, stringify: `{"\udc00\ud800":["\ud800"]}`, units: []string{"k:dc00 d800", "s:d800"}},
	{in: `[["\ud800"],{"k":"\udfff"}]`, stringify: `[["\ud800"],{"k":"\udfff"}]`, units: []string{"s:d800", "k:006b", "s:dfff"}},
	{in: `"\ud800\ud800\ud800"`, stringify: `"\ud800\ud800\ud800"`, units: []string{"s:d800 d800 d800"}},
	{in: `""`, stringify: `""`, units: []string{"s:"}},
	{in: `"plain"`, stringify: `"plain"`, units: []string{"s:0070 006c 0061 0069 006e"}},
	{in: `"\u0000\ud800\u001f"`, stringify: `"\u0000\ud800\u001f"`, units: []string{"s:0000 d800 001f"}},
	{in: `"\ud800\/"`, stringify: `"\ud800/"`, units: []string{"s:d800 002f"}},
	{in: `"x\ud800"`, stringify: `"x\ud800"`, units: []string{"s:0078 d800"}},
	{in: `"\uD800\u00e9"`, stringify: `"\ud800é"`, units: []string{"s:d800 00e9"}},
	{in: `"\uDBFF\uDFFF\uDBFF"`, stringify: "\"\U0010FFFF\\udbff\"", units: []string{"s:dbff dfff dbff"}},
	{in: `[1,"\ud800",true,null,{"a":"\udc00","\udbff\udfff":false}]`, stringify: "[1,\"\\ud800\",true,null,{\"a\":\"\\udc00\",\"\U0010FFFF\":false}]",
		units: []string{"s:d800", "k:0061", "s:dc00", "k:dbff dfff"}},
	{in: `"\uDB40\uDC01\uDB40"`, stringify: "\"\U000E0001\\udb40\"", units: []string{"s:db40 dc01 db40"}},
	{in: `"\uD834\uDD1E"`, stringify: `"𝄞"`, units: []string{"s:d834 dd1e"}},
	// Refused by node; the WTF-8 mode's offsets.
	{in: `"\ud800`, fault: "syntax 7"},
	{in: `"\ud800\`, fault: "syntax 8"},
	{in: `"\ud800\u`, fault: "syntax 9"},
	{in: `"\ud800\ud8`, fault: "syntax 11"},
	{in: `"\ud800\uzzzz"`, fault: "syntax 7"},
	{in: `"\ud800\x"`, fault: "syntax 7"},
	{in: `"\ud800\u1"`, fault: "syntax 7"},
	{in: `"\ud80"`, fault: "syntax 1"},
	{in: `"\ud80g"`, fault: "syntax 1"},
	{in: `["\ud800",]`, fault: "syntax 10"},
	{in: `{"\ud800"}`, fault: "syntax 9"},
	{in: `"\ud800\ud800\x"`, fault: "syntax 13"},
	{in: `"\ud800\udc0"`, fault: "syntax 7"},
	{in: `"\udc00\u"`, fault: "syntax 7"},
	{in: "\"\\ud800\x01\"", fault: "syntax 7"},
}

// jwUnits decodes the body of a JSON string (between its quotes, already
// checked) into UTF-16 units as JSON.parse does: an escape is its unit,
// lone surrogates included, and raw UTF-8 is its scalar's units.
func jwUnits(body string) []uint16 {
	var u []uint16
	for i := 0; i < len(body); {
		if body[i] != '\\' {
			r, n := utf8.DecodeRuneInString(body[i:])
			u = append(u, utf16.Encode([]rune{r})...)
			i += n
			continue
		}
		switch e := body[i+1]; e {
		case 'u':
			var cp uint16
			fmt.Sscanf(body[i+2:i+6], "%04x", &cp)
			u = append(u, cp)
			i += 6
			continue
		case 'b':
			u = append(u, 8)
		case 'f':
			u = append(u, 12)
		case 'n':
			u = append(u, 10)
		case 'r':
			u = append(u, 13)
		case 't':
			u = append(u, 9)
		default:
			u = append(u, uint16(e))
		}
		i += 2
	}
	return u
}

// jwWtf8 encodes units as WTF-8: a high-low pair as its 4-byte scalar,
// any other surrogate as its 3-byte form.
func jwWtf8(u []uint16) []byte {
	var b []byte
	for i := 0; i < len(u); i++ {
		c := rune(u[i])
		if utf16.IsSurrogate(c) && c < 0xDC00 && i+1 < len(u) && u[i+1] >= 0xDC00 && u[i+1] <= 0xDFFF {
			b = utf8.AppendRune(b, utf16.DecodeRune(c, rune(u[i+1])))
			i++
			continue
		}
		if utf16.IsSurrogate(c) {
			b = append(b, byte(0xE0|c>>12), byte(0x80|(c>>6)&0x3F), byte(0x80|c&0x3F))
			continue
		}
		b = utf8.AppendRune(b, c)
	}
	return b
}

// jwQuote is the well-formed JSON.stringify of a string of units: a pair as
// its scalar, a lone surrogate as a lower-case \uXXXX, the controls as
// std.json's formatter writes them.
func jwQuote(u []uint16) string {
	var sb strings.Builder
	sb.WriteByte('"')
	for i := 0; i < len(u); i++ {
		c := rune(u[i])
		switch {
		case c >= 0xD800 && c < 0xDC00 && i+1 < len(u) && u[i+1] >= 0xDC00 && u[i+1] <= 0xDFFF:
			sb.WriteRune(utf16.DecodeRune(c, rune(u[i+1])))
			i++
		case utf16.IsSurrogate(c):
			fmt.Fprintf(&sb, `\u%04x`, c)
		case c == '"':
			sb.WriteString(`\"`)
		case c == '\\':
			sb.WriteString(`\\`)
		case c == 8:
			sb.WriteString(`\b`)
		case c == 12:
			sb.WriteString(`\f`)
		case c == 10:
			sb.WriteString(`\n`)
		case c == 13:
			sb.WriteString(`\r`)
		case c == 9:
			sb.WriteString(`\t`)
		case c < 0x20:
			fmt.Fprintf(&sb, `\u%04x`, c)
		default:
			sb.WriteRune(c)
		}
	}
	sb.WriteByte('"')
	return sb.String()
}

// jwStrsOf is the driver's <strings> for node's units list.
func jwStrsOf(units []string) string {
	var sb strings.Builder
	for _, u := range units {
		kind, list, _ := strings.Cut(u, ":")
		var us []uint16
		for _, f := range strings.Fields(list) {
			var x uint16
			fmt.Sscanf(f, "%04x", &x)
			us = append(us, x)
		}
		sb.WriteString(" " + kind + ":" + hex.EncodeToString(jwWtf8(us)))
	}
	return sb.String()
}

// jwRun builds the driver with flags and runs it on inputs; it returns one
// line per input.
func jwRun(t *testing.T, inputs []string, flags ...string) []string {
	t.Helper()
	exe := jsonBuild(t, map[string]string{"main.mk": jsonWtf8Driver}, nil, flags...)
	var sb strings.Builder
	for _, in := range inputs {
		h := hex.EncodeToString([]byte(in))
		for len(h) > 0 {
			n := min(len(h), 4096)
			sb.WriteString(h[:n] + "\n")
			h = h[n:]
		}
		sb.WriteString(".\n")
	}
	r := runNative(t, exe, sb.String())
	if r.code != 0 {
		t.Fatalf("exit %d\n%s", r.code, r.stderr)
	}
	lines := strings.Split(strings.TrimSuffix(strings.ReplaceAll(r.stdout, "\r\n", "\n"), "\n"), "\n")
	if len(lines) != len(inputs) {
		t.Fatalf("%d lines for %d inputs\n%s", len(lines), len(inputs), r.stdout)
	}
	return lines
}

// jwModes are the builds every driver test runs in.
var jwModes = []struct {
	name  string
	flags []string
}{{"dev", nil}, {"release", []string{"--release"}}, {"native", []string{"--backend", "native"}}}

func TestSTDJSON_Wtf8Surrogates(t *testing.T) {
	// The model agrees with node on every string vector.
	for _, v := range jwVectors {
		if v.fault != "" || v.in[0] != '"' {
			continue
		}
		u := jwUnits(v.in[1 : len(v.in)-1])
		if got := jwQuote(u); got != v.stringify {
			t.Errorf("model %s: stringify %s, node %s", v.in, got, v.stringify)
		}
		if got, want := " s:"+hex.EncodeToString(jwWtf8(u)), jwStrsOf(v.units); got != want {
			t.Errorf("model %s: strings %s, node %s", v.in, got, want)
		}
	}
	var inputs []string
	for _, v := range jwVectors {
		inputs = append(inputs, v.in)
	}
	for _, m := range jwModes {
		t.Run(m.name, func(t *testing.T) {
			lines := jwRun(t, inputs, m.flags...)
			for k, v := range jwVectors {
				want := "S " + jmOutcome([]byte(v.in)) + "\tW "
				if v.fault != "" {
					want += v.fault
				} else {
					want += "ok " + v.stringify + "\t" + jwStrsOf(v.units) + "\trt"
				}
				if lines[k] != want {
					t.Errorf("%s:\n got %q\nwant %q", v.in, lines[k], want)
				}
				// The strict mode refuses every lone surrogate.
				if v.fault == "" && strings.Contains(v.stringify, `\ud`) && !strings.HasPrefix(jmOutcome([]byte(v.in)), "syntax ") {
					t.Errorf("%s: the strict model accepts a lone surrogate", v.in)
				}
			}
		})
	}
}

// jwDoc is a random document and what the WTF-8 mode makes of it.
type jwDoc struct {
	text, format, strs string
}

// jwRandomString writes a random JSON string to d: surrogate escapes of
// every shape and case among plain text, raw scalars and other escapes;
// long ones cross the formatter's 2048-byte buffer.
func jwRandomString(r *rand.Rand, d *jwDoc, kind string) {
	n := r.IntN(12)
	if r.IntN(10) == 0 {
		n = 400 + r.IntN(900)
	}
	var body strings.Builder
	for range n {
		switch k := r.IntN(12); k {
		case 0:
			fmt.Fprintf(&body, []string{`\u%04x`, `\u%04X`}[r.IntN(2)], 0xD800+r.IntN(0x400))
		case 1:
			fmt.Fprintf(&body, []string{`\u%04x`, `\u%04X`}[r.IntN(2)], 0xDC00+r.IntN(0x400))
		case 2:
			c := r.IntN(0x100000)
			fmt.Fprintf(&body, `\u%04x\u%04X`, 0xD800+(c>>10), 0xDC00+(c&0x3FF))
		case 3:
			fmt.Fprintf(&body, `\u%04x\u%04x`, 0xDC00+r.IntN(0x400), 0xD800+r.IntN(0x400))
		case 4:
			body.WriteString([]string{`\"`, `\\`, `\/`, `\b`, `\f`, `\n`, `\r`, `\t`, `\u0000`, `\u001F`, `\u00e9`, `\uD7FF`, `\uE000`}[r.IntN(13)])
		case 5:
			body.WriteString([]string{"é", "😀", "€", "\u0080", "\uD7FF", "\uE000", "\U0010FFFF", "\uFFFD"}[r.IntN(8)])
		default:
			c := byte(0x20 + r.IntN(95))
			if c == '"' || c == '\\' {
				c = 'x'
			}
			body.WriteByte(c)
		}
	}
	u := jwUnits(body.String())
	d.text += `"` + body.String() + `"`
	d.format += jwQuote(u)
	d.strs += " " + kind + ":" + hex.EncodeToString(jwWtf8(u))
}

// jwRandomDoc writes a random document of at most depth levels whose
// leaves are mostly strings.
func jwRandomDoc(r *rand.Rand, d *jwDoc, depth int) {
	k := r.IntN(8)
	if depth <= 0 && k >= 5 {
		k = r.IntN(5)
	}
	switch k {
	case 0:
		d.text += "null"
		d.format += "null"
	case 1:
		d.text += "-12.5e3"
		d.format += "-12.5e3"
	case 2, 3, 4:
		jwRandomString(r, d, "s")
	case 5, 6:
		d.text += "[ "
		d.format += "["
		for i := range r.IntN(5) {
			if i > 0 {
				d.text += " ,\n"
				d.format += ","
			}
			jwRandomDoc(r, d, depth-1)
		}
		d.text += "]"
		d.format += "]"
	default:
		d.text += "{"
		d.format += "{"
		for i := range r.IntN(5) {
			if i > 0 {
				d.text += ","
				d.format += ","
			}
			jwRandomString(r, d, "k")
			d.text += " : "
			d.format += ":"
			jwRandomDoc(r, d, depth-1)
		}
		d.text += "}"
		d.format += "}"
	}
}

func TestSTDJSON_Wtf8Corpus(t *testing.T) {
	r := rand.New(rand.NewPCG(11, 0x77746638))
	var docs []jwDoc
	for range 600 {
		var d jwDoc
		jwRandomDoc(r, &d, 1+r.IntN(4))
		docs = append(docs, d)
	}
	strict := jsonInputs()
	var inputs []string
	for _, d := range docs {
		inputs = append(inputs, d.text)
	}
	inputs = append(inputs, strict...)
	for _, m := range jwModes {
		t.Run(m.name, func(t *testing.T) {
			lines := jwRun(t, inputs, m.flags...)
			bad := 0
			fail := func(format string, args ...any) {
				bad++
				if bad <= 10 {
					t.Errorf(format, args...)
				}
			}
			for k, d := range docs {
				want := "S " + jmOutcome([]byte(d.text)) + "\tW ok " + d.format + "\t" + d.strs + "\trt"
				if lines[k] != want {
					fail("doc %d %.200q:\n got %.300q\nwant %.300q", k, d.text, lines[k], want)
				}
			}
			for k, in := range strict {
				line := lines[len(docs)+k]
				s, w, _ := strings.Cut(line, "\tW ")
				if line == "utf8" {
					s, w = "S utf8", "utf8"
				}
				if want := "S " + jmOutcome([]byte(in)); s != want {
					fail("strict %.200q:\n got %q\nwant %q", in, s, want)
				}
				if strings.HasPrefix(w, "ok ") && !strings.HasSuffix(w, "\trt") {
					fail("%.200q: not a fixed point: %.300q", in, w)
				}
				if jmHasLoneSurrogate([]byte(in)) {
					continue
				}
				// Without a lone surrogate escape both modes agree, offsets
				// and Format included.
				ws, _, _ := strings.Cut(w, "\t")
				if ss := strings.TrimPrefix(s, "S "); ws != ss {
					fail("%.200q: WTF-8 mode %q, strict %q", in, ws, ss)
				}
			}
			if bad > 0 {
				t.Errorf("%d of %d records differ", bad, len(inputs))
			}
		})
	}
}

// jwSuiteAccepts are the i_ files of JSONTestSuite node's JSON.parse
// accepts (among those that are UTF-8, and so reach a parser here).
var jwSuiteAccepts = []string{
	"i_number_double_huge_neg_exp.json", "i_number_huge_exp.json", "i_number_neg_int_huge_exp.json",
	"i_number_pos_double_huge_exp.json", "i_number_real_neg_overflow.json", "i_number_real_pos_overflow.json",
	"i_number_real_underflow.json", "i_number_too_big_neg_int.json", "i_number_too_big_pos_int.json",
	"i_number_very_big_negative_int.json", "i_object_key_lone_2nd_surrogate.json",
	"i_string_1st_surrogate_but_2nd_missing.json", "i_string_1st_valid_surrogate_2nd_invalid.json",
	"i_string_incomplete_surrogate_and_escape_valid.json", "i_string_incomplete_surrogate_pair.json",
	"i_string_incomplete_surrogates_escape_valid.json", "i_string_invalid_lonely_surrogate.json",
	"i_string_invalid_surrogate.json", "i_string_inverted_surrogates_U+1D11E.json",
	"i_string_lone_second_surrogate.json", "i_structure_500_nested_arrays.json",
}

// TestSTDJSON_Wtf8JSONTestSuite runs nst/JSONTestSuite's test_parsing
// through both modes: the strict one as the model says, and the WTF-8 one
// accepting every y_ file, refusing every n_ file, and accepting an i_ file
// that is UTF-8 exactly when node does. It skips without $MK_EVIDENCE.
func TestSTDJSON_Wtf8JSONTestSuite(t *testing.T) {
	ev := os.Getenv("MK_EVIDENCE")
	if ev == "" {
		ev = filepath.Join("..", "..", "Mk-evidence")
	}
	dir := filepath.Join(ev, "jsontestsuite", "test_parsing")
	ents, err := os.ReadDir(dir)
	if err != nil {
		t.Skipf("JSONTestSuite not found at %s: %v", dir, err)
	}
	var names, inputs []string
	for _, e := range ents {
		if !strings.HasSuffix(e.Name(), ".json") {
			continue
		}
		b, err := os.ReadFile(filepath.Join(dir, e.Name()))
		if err != nil {
			t.Fatal(err)
		}
		names = append(names, e.Name())
		inputs = append(inputs, string(b))
	}
	lines := jwRun(t, inputs)
	var y, n, i int
	for k, name := range names {
		line := lines[k]
		if line == "utf8" {
			if name[0] == 'y' {
				t.Errorf("%s: not UTF-8", name)
			}
			continue
		}
		s, w, _ := strings.Cut(line, "\tW ")
		if want := "S " + jmOutcome([]byte(inputs[k])); s != want {
			t.Errorf("%s: strict %q, model %q", name, s, want)
		}
		accepted := strings.HasPrefix(w, "ok ")
		if accepted && !strings.HasSuffix(w, "\trt") {
			t.Errorf("%s: not a fixed point: %q", name, w)
		}
		switch name[0] {
		case 'y':
			y++
			if !accepted {
				t.Errorf("%s must parse: %s", name, w)
			}
		case 'n':
			n++
			if accepted {
				t.Errorf("%s must fail: %s", name, w)
			}
		default:
			i++
			if want := slices.Contains(jwSuiteAccepts, name); accepted != want {
				t.Errorf("%s: accepted %v, node %v: %s", name, accepted, want, firstN(w, 60))
			}
		}
	}
	t.Logf("JSONTestSuite in the WTF-8 mode: %d y_, %d n_, %d i_ checked", y, n, i)
}

// jsonWtf8Accessors exercises Get, Int, Float and Str on a DomValueWtf8 and
// WriteWtf8 on a string built from UTF-16 units.
const jsonWtf8Accessors = `import std.json
import std.text.wtf8

export Main(sys: &System): json.Error|WriteError!void {
    var out := sys.Stdout()
    v := try json.ParseDomWtf8(sys.arena, "{\"a\":1,\"b\":\"\\ud800x\",\"a\":2.5,\"\\udc00\":\"y\",\"n\":[7,null,\"\\ud83d\\ude00\"]}")
    a := v.Get("a") else { return }
    try Print(mut out, "a int={i} float={f}\n", (i: a.Int().IsSome(), f: a.Float() else { 0.0 }))
    b := v.Get("b") else { return }
    bs := b.Str() else { return }
    try out.Str("b")
    for c in bs.AsBytes() {
        try Print(mut out, " {c}", (c: c))
    }
    try Print(mut out, " utf8={u}\n", (u: bs.Str().IsSome()))
    try Print(mut out, "zz={z} top.Int={i} top.Str={s}\n", (z: v.Get("zz").IsSome(), i: v.Int().IsSome(), s: v.Str().IsSome()))
    n := v.Get("n") else { return }
    try Print(mut out, "n.Get={g} n.Str={s}\n", (g: n.Get("a").IsSome(), s: n.Str().IsSome()))
    match n {
        .Array(items) {
            xs := items.Items()
            x0 := xs[0].Int() else { return }
            s2 := xs[2].Str() else { return }
            u2 := s2.Str() else { return }
            try Print(mut out, "n[0]={x} n[1].Float={f} n[2]={u} {l}\n", (x: x0, f: xs[1].Float().IsSome(), u: u2, l: s2.Len()))
        }
        _ {}
    }
    units := [u16(0xD800), u16(0x41), u16(0xD83D), u16(0xDE00), u16(0xDC00), u16(0x22), u16(0x0A), u16(0xDBFF)]
    w := try wtf8.FromUtf16(sys.arena, units[..])
    try json.WriteWtf8(mut out, w)
    try out.Str("\n")
}
`

// jsonWtf8Built formats hand-built DomValueWtf8s to stdout: a Number whose
// text is not a JSON number fails with WriteError alone or in an array
// (nothing of it written), and a key and a string built from UTF-16 units
// keep their lone surrogates as escapes.
const jsonWtf8Built = `import std.json
import std.text.wtf8

Show(out: mut Writer, v: &json.DomValueWtf8): WriteError!void {
    v.Format(out) else {
        try out.Str("writeerror\n")
        return
    }
    try out.Str("\n")
}

export Main(sys: &System): OutOfMemory|WriteError!void {
    var out := sys.Stdout()
    bad := json.DomValueWtf8.Number(text: "01")
    try Show(mut out, &bad)
    good := json.DomValueWtf8.Number(text: "-1.5e3")
    try Show(mut out, &good)
    var l := List[json.DomValueWtf8].New(sys.arena)
    try l.Push(json.DomValueWtf8.Number(text: "7"))
    try l.Push(json.DomValueWtf8.Number(text: "nan"))
    arr := json.DomValueWtf8.Array(items: l)
    try Show(mut out, &arr)
    units := [u16(0xDC00), u16(0x61), u16(0xD800)]
    k := try wtf8.FromUtf16(sys.arena, units[..])
    var ms := List[json.DomMemberWtf8].New(sys.arena)
    try ms.Push(json.DomMemberWtf8(key: k, value: json.DomValueWtf8.Text(s: k)))
    try ms.Push(json.DomMemberWtf8(key: wtf8.Wtf8.FromStr("n"), value: json.DomValueWtf8.Null))
    obj := json.DomValueWtf8.Object(members: ms)
    try Show(mut out, &obj)
}
`

func TestSTDJSON_Wtf8FormatBuilt(t *testing.T) {
	want := "writeerror\n-1.5e3\nwriteerror\n" + `{"\udc00a\ud800":"\udc00a\ud800","n":null}` + "\n"
	for _, m := range jwModes {
		t.Run(m.name, func(t *testing.T) {
			exe := jsonBuild(t, map[string]string{"main.mk": jsonWtf8Built}, nil, m.flags...)
			wantRun(t, runNative(t, exe, ""), 0, want)
		})
	}
}

func TestSTDJSON_Wtf8Accessors(t *testing.T) {
	want := "a int=false float=2.5\n" +
		"b 237 160 128 120 utf8=false\n" +
		"zz=false top.Int=false top.Str=false\n" +
		"n.Get=false n.Str=false\n" +
		"n[0]=7 n[1].Float=false n[2]=😀 4\n" +
		`"\ud800A😀\udc00\"\n\udbff"` + "\n"
	for _, m := range jwModes {
		t.Run(m.name, func(t *testing.T) {
			exe := jsonBuild(t, map[string]string{"main.mk": jsonWtf8Accessors}, nil, m.flags...)
			wantRun(t, runNative(t, exe, ""), 0, want)
		})
	}
}
