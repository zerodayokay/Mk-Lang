// Why: gen json.Codec reads JSON straight into typed values through
// json.Decoder, with no tree in between, and the options that guard an
// untrusted input (duplicate keys, key counts, depth, unknown keys) are
// enforced inside every value, the skipped ones included; both the
// agreement with the tree path and each guard need pinning.
// What: TestSTDJSON_Decode* — ParseJson against ParseDom + FromDom over
// the codec corpus, real error offsets, every DecodeOptions guard on the
// inline and the spilled duplicate-key paths, escaped keys, a custom
// DecodeJson field, `json: not_null`, strict integers, and a decode in an
// arena that has no room left.
// How: Mk programs built with the shipping generators read framed records
// (jsonRecords) from stdin and print one line per record, which the tests
// compare with tables.

package std

import (
	"fmt"
	"strings"
	"testing"
)

// jsonParityMain decodes each record into All twice, through ParseDom +
// FromDom and through ParseJson, and prints "<dom>|<stream>", each side
// "ok <FormatJson>", "mismatch <offset>", "syntax <offset>" or "other".
const jsonParityMain = `
FromTree(a: &Arena, text: str into a): js.Error!All from a {
    v := try js.ParseDom(a, text)
    return try All.FromDom(a, &v)
}

export Main(sys: &System): js.Error|Utf8Error|ReadError|WriteError|ParseError!void {
    var inp := sys.Stdin()
    buf := try sys.arena.Slice[u8](1 << 20)
    n := try inp.ReadAll(buf)
    data := buf[0..n]
    var out := sys.Stdout()
    var i := 0
    for i < n {
        var j := i
        for data[j] != 0x0A {
            j += 1
        }
        head := try str.From(data[i..j])
        len := Cast[int](try head.ParseInt())
        text := try str.From(data[j + 1..j + 1 + len])
        i = j + 1 + len
        match FromTree(sys.arena, text) {
            ok(x) {
                try out.Str("ok ")
                try x.FormatJson(mut out)
            }
            err(js.Mismatch(offset)) {
                try Print(mut out, "mismatch {offset}", (offset: offset))
            }
            err(js.Syntax(offset)) {
                try Print(mut out, "syntax {offset}", (offset: offset))
            }
            err(_) {
                try out.Str("other")
            }
        }
        try out.Str("|")
        match All.ParseJson(sys.arena, text) {
            ok(x) {
                try out.Str("ok ")
                try x.FormatJson(mut out)
            }
            err(js.Mismatch(offset)) {
                try Print(mut out, "mismatch {offset}", (offset: offset))
            }
            err(js.Syntax(offset)) {
                try Print(mut out, "syntax {offset}", (offset: offset))
            }
            err(_) {
                try out.Str("other")
            }
        }
        try out.Str("\n")
    }
}
`

// TestSTDJSON_DecodeParity: on every record of the codec corpus, ParseJson
// gives what ParseDom + FromDom gives. A value both read prints the same
// JSON; a Mismatch from FromDom (offset -1) is a Mismatch from ParseJson at
// a real offset inside the text; a Syntax from ParseDom is a Syntax from
// ParseJson at the same offset.
func TestSTDJSON_DecodeParity(t *testing.T) {
	var inputs []string
	for _, c := range jsonCodecCases {
		inputs = append(inputs, c.in)
	}
	for _, mode := range []string{"dev", "release"} {
		t.Run(mode, func(t *testing.T) {
			var flags []string
			if mode == "release" {
				flags = []string{"--release"}
			}
			exe := jsonBuild(t, map[string]string{"main.mk": jsonCodecTypes + jsonParityMain}, nil, flags...)
			r := runNative(t, exe, jsonRecords(inputs))
			if r.code != 0 {
				t.Fatalf("exit %d\n%s\n%s", r.code, r.stdout, r.stderr)
			}
			got := strings.Split(strings.TrimSuffix(strings.ReplaceAll(r.stdout, "\r\n", "\n"), "\n"), "\n")
			if len(got) != len(inputs) {
				t.Fatalf("%d lines for %d cases:\n%s", len(got), len(inputs), r.stdout)
			}
			for k, c := range jsonCodecCases {
				dom, stream, ok := strings.Cut(got[k], "|")
				if !ok {
					t.Fatalf("case %d: no separator in %q", k, got[k])
				}
				if dom != c.want {
					t.Errorf("case %d %q: FromDom gives %s, want %s", k, c.in, dom, c.want)
				}
				switch {
				case strings.HasPrefix(dom, "ok "), strings.HasPrefix(dom, "syntax "):
					if stream != dom {
						t.Errorf("case %d %q:\nParseJson %s\n  FromDom %s", k, c.in, stream, dom)
					}
				case dom == "mismatch -1":
					var at int
					if _, err := fmt.Sscanf(stream, "mismatch %d", &at); err != nil || at < 0 || at >= len(c.in) {
						t.Errorf("case %d %q: ParseJson gives %s, want a Mismatch inside the text", k, c.in, stream)
					}
				default:
					t.Errorf("case %d %q: unexpected FromDom result %s", k, c.in, dom)
				}
			}
		})
	}
}

// jsonDecodeTypes is the record the guard tests read: required fields, an
// optional nested codec struct, a `json: not_null` string, and Aud, whose
// DecodeJson is written by hand (a non-empty string, or a non-empty array
// of strings, of which it keeps the first and the count).
const jsonDecodeTypes = `import js = std.json

struct Inner {
    export a: i32
}

struct Aud {
    export first: str
    export n: int
}

impl js.Json for Aud {
    FormatJson(&self, w: mut Writer): WriteError!void {
        try w.Str("{\"first\":")
        try js.WriteStr(w, self.first)
        try w.Str(",\"n\":")
        try (&self.n).Format(w)
        try w.Str("}")
    }
}

impl js.Decode for Aud {
    DecodeJson(a: &Arena, d: mut js.Decoder): js.Error!Aud from a {
        kind := try d.Peek()
        at := d.Offset()
        match kind {
            .String {
                s := try d.ReadStr(a)
                if s.Len() == 0 {
                    fail js.Mismatch(offset: at)
                }
                return Aud(first: s, n: 1)
            }
            .Array {
                var c := try d.BeginArray()
                var first := ""
                for {
                    more := try d.NextElem(mut c)
                    if !more {
                        break
                    }
                    elem := d.Offset()
                    s := try d.ReadStr(a)
                    if s.Len() == 0 {
                        fail js.Mismatch(offset: elem)
                    }
                    if c.Count() == 1 {
                        first = s
                    }
                }
                if c.Count() == 0 {
                    fail js.Mismatch(offset: at)
                }
                return Aud(first: first, n: c.Count())
            }
            _ {}
        }
        fail d.Mismatched()
    }
}

struct Doc {
    export id: u32
    export tags: List[str]
    export inner: ?Inner
    /// json: not_null
    export nn: ?str
    export aud: ?Aud
}

gen js.Codec(Inner)
gen js.Codec(Doc)
`

// jsonDecodeMain reads records whose first byte names the options and the
// rest is the JSON: d defaults, k reject_duplicate_keys, m max_keys 3,
// u reject_unknown_keys, z max_depth 2, s all four (max_keys 4,
// max_depth 4). It prints "ok <FormatJson>" or the error and its offset.
const jsonDecodeMain = `
Options(mode: str): js.DecodeOptions {
    var o := js.DecodeOptions.Default()
    match mode {
        "k" {
            o.reject_duplicate_keys = true
        }
        "m" {
            o.max_keys = 3
        }
        "u" {
            o.reject_unknown_keys = true
        }
        "z" {
            o.max_depth = 2
        }
        "s" {
            o.max_depth = 4
            o.max_keys = 4
            o.reject_duplicate_keys = true
            o.reject_unknown_keys = true
        }
        _ {}
    }
    return o
}

export Main(sys: &System): js.Error|Utf8Error|ReadError|WriteError|ParseError!void {
    var inp := sys.Stdin()
    buf := try sys.arena.Slice[u8](1 << 20)
    n := try inp.ReadAll(buf)
    data := buf[0..n]
    var out := sys.Stdout()
    var i := 0
    for i < n {
        var j := i
        for data[j] != 0x0A {
            j += 1
        }
        head := try str.From(data[i..j])
        len := Cast[int](try head.ParseInt())
        mode := try str.From(data[j + 1..j + 2])
        text := try str.From(data[j + 2..j + 1 + len])
        i = j + 1 + len
        match Doc.ParseJsonWith(sys.arena, text, Options(mode)) {
            ok(x) {
                try out.Str("ok ")
                try x.FormatJson(mut out)
            }
            err(js.Syntax(offset)) {
                try Print(mut out, "syntax {offset}", (offset: offset))
            }
            err(js.Mismatch(offset)) {
                try Print(mut out, "mismatch {offset}", (offset: offset))
            }
            err(js.Depth(offset)) {
                try Print(mut out, "depth {offset}", (offset: offset))
            }
            err(js.DuplicateKey(offset)) {
                try Print(mut out, "dup {offset}", (offset: offset))
            }
            err(js.TooManyKeys(offset)) {
                try Print(mut out, "keys {offset}", (offset: offset))
            }
            err(js.UnknownKey(offset)) {
                try Print(mut out, "unknown {offset}", (offset: offset))
            }
            err(_) {
                try out.Str("other")
            }
        }
        try out.Str("\n")
    }
}
`

// jsonDecodeCase is one record: mode is the options letter (see
// jsonDecodeMain). want is the line the program prints; when at is set,
// want is an error name, and its offset is that of the first occurrence of
// at in the text.
type jsonDecodeCase struct {
	mode, in, want, at string
}

// jsonOK is the line for a Doc with id and tags and the rest left out.
func jsonOK(id, tags string) string {
	return `ok {"id":` + id + `,"tags":` + tags + `,"inner":null,"aud":null}`
}

// jsonManyKeys is an object of n distinct keys k0..k(n-1), each 0, then
// tail (members starting with a comma) before the '}'.
func jsonManyKeys(n int, tail string) string {
	var sb strings.Builder
	sb.WriteByte('{')
	for k := 0; k < n; k++ {
		if k > 0 {
			sb.WriteByte(',')
		}
		fmt.Fprintf(&sb, `"k%d":0`, k)
	}
	sb.WriteString(tail)
	sb.WriteByte('}')
	return sb.String()
}

// jsonNestObjects is n objects, each but the innermost holding the next
// under "k".
func jsonNestObjects(n int) string {
	return strings.Repeat(`{"k":`, n-1) + "{}" + strings.Repeat("}", n-1)
}

func jsonDecodeCases() []jsonDecodeCase {
	const base = `{"id":1,"tags":[]`
	nest := func(n int) string { return strings.Repeat("[", n) + strings.Repeat("]", n) }
	// x is where a nested value of "x" starts after base.
	x := len(base) + len(`,"x":`)
	return []jsonDecodeCase{
		// Shapes that read.
		{"d", `{"id":1,"tags":["x"]}`, jsonOK("1", `["x"]`), ""},
		{"d", ` {"aud":["p","q"],"nn":"v","inner":{"a":-2},"tags":[],"id":7} `,
			`ok {"id":7,"tags":[],"inner":{"a":-2},"nn":"v","aud":{"first":"p","n":2}}`, ""},
		{"d", base + `,"aud":"solo"}`, `ok {"id":1,"tags":[],"inner":null,"aud":{"first":"solo","n":1}}`, ""},
		{"d", base + `,"inner":null,"aud":null}`, jsonOK("1", "[]"), ""},
		{"d", `{"id":4294967295,"tags":[],"inner":{"a":-2147483648}}`,
			`ok {"id":4294967295,"tags":[],"inner":{"a":-2147483648},"aud":null}`, ""},
		// Duplicates: the last wins by default.
		{"d", `{"id":1,"id":2,"tags":[]}`, jsonOK("2", "[]"), ""},
		{"d", base + `,"z":1,"z":{"z":2,"z":3}}`, jsonOK("1", "[]"), ""},

		// The custom DecodeJson field and not_null.
		{"d", base + `,"aud":[]}`, "mismatch", `[]}`},
		{"d", base + `,"aud":["p",1]}`, "mismatch", `1]`},
		{"d", base + `,"aud":["p",""]}`, "mismatch", `""]`},
		{"d", base + `,"aud":""}`, "mismatch", `""}`},
		{"d", base + `,"aud":{}}`, "mismatch", `{}}`},
		{"d", base + `,"nn":null}`, "mismatch", `null`},
		{"d", base + `,"nn":1}`, "mismatch", `1}`},

		// Offsets of mismatches: the value's first byte; a missing field
		// at the object's '{'.
		{"d", `  {"tags":[]}`, "mismatch", `{`},
		{"d", `[]`, "mismatch 0", ""},
		{"d", `"x"`, "mismatch 0", ""},
		{"d", `{"id":"1","tags":[]}`, "mismatch", `"1"`},
		{"d", `{"id":1,"tags":[1]}`, "mismatch", `1]`},
		{"d", `{"id":1,"tags":{}}`, "mismatch", `{}`},
		{"d", base + `,"inner":{"a":"x"}}`, "mismatch", `"x"`},
		{"d", base + `,"inner":{}}`, "mismatch", `{}`},

		// Strict integers: digits alone for unsigned, no fraction or
		// exponent, the type's range.
		{"d", `{"id":1.0,"tags":[]}`, "mismatch", `1.0`},
		{"d", `{"id":1e2,"tags":[]}`, "mismatch", `1e2`},
		{"d", `{"id":-1,"tags":[]}`, "mismatch", `-1`},
		{"d", `{"id":-0,"tags":[]}`, "mismatch", `-0`},
		{"d", `{"id":4294967296,"tags":[]}`, "mismatch", `4294967296`},
		{"d", `{"id":99999999999999999999999,"tags":[]}`, "mismatch", `9`},
		{"d", base + `,"inner":{"a":-2147483649}}`, "mismatch", `-2147483649`},
		{"d", base + `,"inner":{"a":2147483648}}`, "mismatch", `2147483648`},
		// Text that is not JSON is Syntax, even where a number is read.
		{"d", `{"id":01,"tags":[]}`, "syntax", `1,`},
		{"d", `{"id":+1,"tags":[]}`, "syntax", `+`},
		{"d", `{"id":1.,"tags":[]}`, "syntax", `,"tags`},

		// Syntax: trailing text, commas, keys, literals, control bytes,
		// escapes, the text's end.
		{"d", base + `} x`, "syntax", `x`},
		{"d", base + `}{}`, "syntax", `{}`},
		{"d", base + `,}`, "syntax", `}`},
		{"d", `{"id":1 "tags":[]}`, "syntax", `"tags`},
		{"d", `{id:1}`, "syntax 1", ""},
		{"d", base + `,"z":tru}`, "syntax", `}`},
		{"d", base + `,"z":[1,]}`, "syntax", `]}`},
		{"d", base + `,"z":{"a":1,}}`, "syntax", `}}`},
		{"d", `{"id":1,"tags":["a` + "\t" + `b"]}`, "syntax", "\t"},
		{"d", base + `,"z":"a` + "\t" + `b"}`, "syntax", "\t"},
		{"d", base + `,"a` + "\n" + `b":1}`, "syntax", "\n"},
		{"d", base + `,"z":"\x"}`, "syntax", `\x`},
		{"d", base + `,"z":"\ud800"}`, "syntax", `\ud800`},
		{"d", `{"id":1,"tags":["\udc00"]}`, "syntax", `\udc00`},
		{"d", ``, "syntax 0", ""},
		{"d", `   `, "syntax 3", ""},
		{"d", base, "syntax 17", ""},
		{"d", base + `,"z":[1,2`, "syntax 26", ""},

		// reject_duplicate_keys: known and unknown keys, at the second
		// key's quote; an escaped key is its decoded text.
		{"k", `{"id":1,"id":2,"tags":[]}`, "dup", `"id":2`},
		{"k", `{"id":1,"tags":[],"tags":[]}`, "dup", `"tags":[]}`},
		{"k", base + `,"z":1,"z":2}`, "dup", `"z":2`},
		{"k", base + `,"\u0069d":3}`, "dup", `"\u0069d"`},
		{"k", `{"\u0069d":1,"tags":[],"id":3}`, "dup", `"id":3`},
		{"k", base + `,"zz":1,"z\u007a":2}`, "dup", `"z\u007a"`},
		{"k", base + `,"z\u007a":1,"zz":2}`, "dup", `"zz":2`},
		// ...inside nested values, read and skipped alike.
		{"k", base + `,"inner":{"a":1,"a":2}}`, "dup", `"a":2`},
		{"k", base + `,"x":{"a":1,"a":2}}`, "dup", `"a":2`},
		{"k", base + `,"x":[{"q":{"b":1,"b":2}}]}`, "dup", `"b":2`},
		{"k", base + `,"aud":"p","aud":"q"}`, "dup", `"aud":"q"`},
		// ...and equal keys in different objects are no duplicates.
		{"k", base + `,"a":1,"x":{"a":2}}`, jsonOK("1", "[]"), ""},
		{"k", base + `,"x":{"a":1},"y":{"a":2}}`, jsonOK("1", "[]"), ""},
		{"k", base + `,"x":[{"a":1},{"a":2}],"a":3}`, jsonOK("1", "[]"), ""},
		{"k", base + `,"inner":{"a":1},"a":2}`, `ok {"id":1,"tags":[],"inner":{"a":1},"aud":null}`, ""},
		{"k", base + `,"ab":1,"a":2,"b":3,"ba":4}`, jsonOK("1", "[]"), ""},
		// ...past the inline key store (32 keys), where keys spill to a set.
		{"k", `{"id":1,"tags":[],"x":` + jsonManyKeys(40, "") + `}`, jsonOK("1", "[]"), ""},
		{"k", `{"id":1,"tags":[],"x":` + jsonManyKeys(40, `,"k3":1`) + `}`, "dup", `"k3":1`},
		{"k", `{"id":1,"tags":[],"x":` + jsonManyKeys(40, `,"k37":1`) + `}`, "dup", `"k37":1`},
		{"k", `{"id":1,"tags":[],"x":` + jsonManyKeys(40, `,"k\u0033":1`) + `}`, "dup", `"k\u0033"`},
		{"k", `{"id":1,"tags":[],"x":` + jsonManyKeys(40, `,"y":{"k3":1,"k3":2}`) + `}`, "dup", `"k3":2`},
		{"k", `{"id":1,"tags":[],"x":` + jsonManyKeys(40, `,"y":{"k3":1}`) + `,"k3":2}`, jsonOK("1", "[]"), ""},
		{"k", jsonManyKeys(40, `,"id":1,"tags":[]`), jsonOK("1", "[]"), ""},
		{"k", jsonManyKeys(40, `,"id":1,"tags":[],"k39":1`), "dup", `"k39":1`},
		// Escaped unknown keys stay in the inline store, compared by what
		// they decode to: two escaped forms, a repeated escape, a surrogate
		// pair and its UTF-8, a two-character escape, and keys of one length
		// that differ.
		{"k", base + `,"\u0061b":1,"a\u0062":2}`, "dup", `"a\u0062"`},
		{"k", base + `,"\u0061":1,"\u0061":2}`, "dup", `"\u0061":2`},
		{"k", base + `,"\ud83d\ude00":1,"😀":2}`, "dup", `"😀"`},
		{"k", base + `,"😀":1,"\ud83d\ude00":2}`, "dup", `"\ud83d`},
		{"k", base + `,"a\nb":1,"a\u000ab":2}`, "dup", `"a\u000ab"`},
		{"k", base + `,"\u0061c":1,"ab":2,"\u0062":3,"a":4}`, jsonOK("1", "[]"), ""},
		// ...across nested objects sharing the store: an escaped key of an
		// outer object stays decodable after an inner one closes, and a slot
		// an escaped key held is reused by a plain one.
		{"k", base + `,"\u0062":{"\u0061":1,"b":2},"b":3}`, "dup", `"b":3`},
		{"k", base + `,"x":{"\u0061\u0061":1},"aa":2,"aa":3}`, "dup", `"aa":3`},
		// ...and when they spill: past 32 keys, an escaped key before the
		// spill repeated after it, escaped repeats after it, and an escaped
		// key too long for the inline store.
		{"k", base + `,"x":{"\u0061":0,` + jsonManyKeys(40, `,"a":1`)[1:] + `}`, "dup", `"a":1`},
		{"k", base + `,"x":` + jsonManyKeys(40, `,"\u0061":1,"\u0061":2`) + `}`, "dup", `"\u0061":2`},
		{"k", base + `,"` + strings.Repeat(`\u0061`, 12) + `":1,"aaaaaaaaaaaa":2}`, "dup", `"aaaaaaaaaaaa"`},
		{"k", base + `,"aaaaaaaaaaaa":1,"` + strings.Repeat(`\u0061`, 12) + `":2}`, "dup", `"\u0061`},
		{"k", base + `,"` + strings.Repeat(`\u0061`, 12) + `":1,"` + strings.Repeat(`\u0061`, 11) + `b":2}`, jsonOK("1", "[]"), ""},

		// max_keys 3: TooManyKeys at the first key past it, in every object.
		{"m", base + `,"inner":null}`, jsonOK("1", "[]"), ""},
		{"m", base + `,"x":1,"y":2}`, "keys", `"y"`},
		{"m", `{"id":1,"tags":[],"x":{"a":1,"b":2,"c":3,"d":4}}`, "keys", `"d"`},
		{"m", `{"id":1,"tags":[],"x":[{"a":1,"b":2,"c":3,"d":4}]}`, "keys", `"d"`},
		{"m", `{"id":1,"tags":[],"inner":{"a":1,"b":2,"c":3,"d":4}}`, "keys", `"d"`},

		// max_depth 2, and the default 512, in read and skipped values.
		{"z", `{"id":1,"tags":[]}`, jsonOK("1", "[]"), ""},
		{"z", base + `,"x":[1]}`, jsonOK("1", "[]"), ""},
		{"z", base + `,"x":[[1]]}`, "depth", `[1]`},
		{"z", base + `,"x":{"y":{}}}`, "depth", `{}`},
		{"z", `{"id":1,"tags":[[]]}`, "depth", `[]]`},
		{"z", base + `,"inner":{"a":1}}`, `ok {"id":1,"tags":[],"inner":{"a":1},"aud":null}`, ""},
		{"z", base + `,"aud":["p"]}`, `ok {"id":1,"tags":[],"inner":null,"aud":{"first":"p","n":1}}`, ""},
		{"d", base + `,"x":` + nest(511) + `}`, jsonOK("1", "[]"), ""},
		// The 512th '[' of x is at depth 513.
		{"d", base + `,"x":` + nest(512) + `}`, fmt.Sprintf("depth %d", x+511), ""},
		// ...and while keys are checked, where a skip recurses per level,
		// through arrays and objects alike.
		{"k", base + `,"x":` + nest(511) + `}`, jsonOK("1", "[]"), ""},
		{"k", base + `,"x":` + nest(512) + `}`, fmt.Sprintf("depth %d", x+511), ""},
		{"k", base + `,"x":` + jsonNestObjects(511) + `}`, jsonOK("1", "[]"), ""},
		{"k", base + `,"x":` + jsonNestObjects(512) + `}`, fmt.Sprintf("depth %d", x+511*len(`{"k":`)), ""},
		{"m", base + `,"x":` + nest(511) + `}`, jsonOK("1", "[]"), ""},
		{"m", base + `,"x":` + jsonNestObjects(512) + `}`, fmt.Sprintf("depth %d", x+511*len(`{"k":`)), ""},

		// reject_unknown_keys: at the key, in a codec struct at any level;
		// values skipped inside an unknown key are not looked at.
		{"u", base + `}`, jsonOK("1", "[]"), ""},
		{"u", base + `,"q":1}`, "unknown", `"q"`},
		{"u", base + `,"inner":{"a":1,"b":2}}`, "unknown", `"b"`},
		{"u", base + `,"aud":["p"]}`, `ok {"id":1,"tags":[],"inner":null,"aud":{"first":"p","n":1}}`, ""},
		{"d", base + `,"q":1,"inner":{"a":1,"b":2}}`, `ok {"id":1,"tags":[],"inner":{"a":1},"aud":null}`, ""},

		// All four at once.
		{"s", `{"id":9,"tags":["a"],"inner":{"a":1},"aud":["p"]}`,
			`ok {"id":9,"tags":["a"],"inner":{"a":1},"aud":{"first":"p","n":1}}`, ""},
		{"s", `{"id":9,"tags":["a"],"inner":{"a":1,"a":1}}`, "dup", `"a":1}`},
		{"s", `{"id":9,"tags":["a"],"inner":null,"nn":"x","aud":"p"}`, "keys", `"aud"`},
		{"s", `{"id":9,"tags":["a"],"zz":0}`, "unknown", `"zz"`},
	}
}

// TestSTDJSON_DecodeGuards runs jsonDecodeCases through ParseJsonWith in
// dev and release builds.
func TestSTDJSON_DecodeGuards(t *testing.T) {
	cases := jsonDecodeCases()
	var inputs []string
	var wants []string
	for k, c := range cases {
		inputs = append(inputs, c.mode+c.in)
		want := c.want
		if c.at != "" {
			at := strings.Index(c.in, c.at)
			if at < 0 {
				t.Fatalf("case %d: %q not in %q", k, c.at, c.in)
			}
			want = fmt.Sprintf("%s %d", c.want, at)
		}
		wants = append(wants, want)
	}
	for _, mode := range []string{"dev", "release"} {
		t.Run(mode, func(t *testing.T) {
			var flags []string
			if mode == "release" {
				flags = []string{"--release"}
			}
			exe := jsonBuild(t, map[string]string{"main.mk": jsonDecodeTypes + jsonDecodeMain}, nil, flags...)
			r := runNative(t, exe, jsonRecords(inputs))
			if r.code != 0 {
				t.Fatalf("exit %d\n%s\n%s", r.code, r.stdout, r.stderr)
			}
			got := strings.Split(strings.TrimSuffix(strings.ReplaceAll(r.stdout, "\r\n", "\n"), "\n"), "\n")
			if len(got) != len(cases) {
				t.Fatalf("%d lines for %d cases:\n%s", len(got), len(cases), r.stdout)
			}
			for k, c := range cases {
				if got[k] != wants[k] {
					in := c.in
					if len(in) > 120 {
						in = in[:120] + "..."
					}
					t.Errorf("case %d %s %q:\n got %s\nwant %s", k, c.mode, in, got[k], wants[k])
				}
			}
		})
	}
}

// jsonNoRoomMain fills an arena (on a mem.Limit that refuses its second
// chunk) until a one-byte allocation fails, then decodes the record into
// Nums three ways: ParseJson, ParseJsonWith(reject_duplicate_keys), and
// ParseDom + FromDom. The first two must allocate nothing.
const jsonNoRoomMain = `import js = std.json
import std.mem

struct Nums {
    export a: i64
    export b: f64
    export c: bool
    export d: ?u32
    export e: List[i32]
}

gen js.Codec(Nums)
gen js.DomCodec(Nums)

FromTree(a: &Arena, text: str into a): js.Error!Nums from a {
    v := try js.ParseDom(a, text)
    return try Nums.FromDom(a, &v)
}

export Main(sys: &System): Utf8Error|ReadError|WriteError|OutOfMemory!void {
    var inp := sys.Stdin()
    buf := try sys.arena.Slice[u8](1 << 20)
    n := try inp.ReadAll(buf)
    text := try str.From(buf[0..n])
    var out := sys.Stdout()
    lim := mem.Limit.New(sys.heap.Alloc(), 4096)
    a := try Arena.NewIn(lim.Alloc())
    defer a.Free()
    var filled := 0
    for {
        _ = a.Slice[u8](1) else {
            break
        }
        filled += 1
    }
    try Print(mut out, "filled {f}\n", (f: filled > 0))
    match Nums.ParseJson(&a, text) {
        ok(x) {
            try Print(mut out, "stream ok {a}\n", (a: x.a))
        }
        err(OutOfMemory) {
            try out.Str("stream oom\n")
        }
        err(_) {
            try out.Str("stream other\n")
        }
    }
    var k := js.DecodeOptions.Default()
    k.reject_duplicate_keys = true
    match Nums.ParseJsonWith(&a, text, k) {
        ok(x) {
            try Print(mut out, "strict ok {a}\n", (a: x.a))
        }
        err(OutOfMemory) {
            try out.Str("strict oom\n")
        }
        err(_) {
            try out.Str("strict other\n")
        }
    }
    match FromTree(&a, text) {
        ok(x) {
            try Print(mut out, "dom ok {a}\n", (a: x.a))
        }
        err(OutOfMemory) {
            try out.Str("dom oom\n")
        }
        err(_) {
            try out.Str("dom other\n")
        }
    }
}
`

// TestSTDJSON_DecodeNoAlloc: ParseJson and ParseJsonWith with
// reject_duplicate_keys read a struct of numbers, a list being the one
// exception (an empty List allocates nothing), out of a text of nested
// unknown members, unescaped keys and fewer than 33 keys per object, with
// no allocation at all: in an arena with no room left they succeed, where
// ParseDom runs out of memory.
func TestSTDJSON_DecodeNoAlloc(t *testing.T) {
	var sb strings.Builder
	sb.WriteString(`{"a":-42,"skip":[`)
	for k := 0; k < 200; k++ {
		if k > 0 {
			sb.WriteByte(',')
		}
		fmt.Fprintf(&sb, `{"n":%d,"s":"text %d","t":[true,false,null,1.5e3],"o":{"p":{"q":[]}}}`, k, k)
	}
	sb.WriteString(`],"b":2.5,"c":true,"d":null,"e":[],"z":{"y":"x"}}`)
	exe := jsonBuild(t, map[string]string{"main.mk": jsonNoRoomMain}, nil, "--release")
	r := runNative(t, exe, sb.String())
	if r.code != 0 {
		t.Fatalf("exit %d\n%s\n%s", r.code, r.stdout, r.stderr)
	}
	got := strings.ReplaceAll(r.stdout, "\r\n", "\n")
	want := "filled true\nstream ok -42\nstrict ok -42\ndom oom\n"
	if got != want {
		t.Fatalf("got:\n%s\nwant:\n%s", got, want)
	}
}

// jsonEscapedKeyMain reads One with reject_duplicate_keys from an arena on
// a mem.Limit and prints "ok <a> <bytes>", with the bytes the decode took
// from the limit, or "err".
const jsonEscapedKeyMain = `import js = std.json
import std.mem

struct One {
    export a: i64
}

gen js.Codec(One)

export Main(sys: &System): Utf8Error|ReadError|WriteError|OutOfMemory!void {
    var inp := sys.Stdin()
    buf := try sys.arena.Slice[u8](1 << 20)
    n := try inp.ReadAll(buf)
    text := try str.From(buf[0..n])
    var out := sys.Stdout()
    lim := mem.Limit.New(sys.heap.Alloc(), 1 << 30)
    a := try Arena.NewIn(lim.Alloc())
    defer a.Free()
    var k := js.DecodeOptions.Default()
    k.reject_duplicate_keys = true
    before := lim.Bytes()
    match One.ParseJsonWith(&a, text, k) {
        ok(x) {
            try Print(mut out, "ok {a} {b}\n", (a: x.a, b: lim.Bytes() - before))
        }
        err(_) {
            try out.Str("err\n")
        }
    }
}
`

// TestSTDJSON_DecodeEscapedKeyAlloc: with reject_duplicate_keys, an object
// whose few unknown keys hold escapes keeps them in the decoder's inline
// store, so skipping thousands of such objects allocates only the decoded
// keys (NextKey's copies), not a set per object.
func TestSTDJSON_DecodeEscapedKeyAlloc(t *testing.T) {
	const objects = 4000
	// perKey bounds what one decoded key may cost: its copy of at most the
	// key's raw length (6 bytes for a) and the arena's rounding.
	const perKey = 16
	text := func(key string) string {
		return `{"a":0,"s":[` + strings.TrimSuffix(strings.Repeat(`{"`+key+`":0},`, objects), ",") + `]}`
	}
	exe := jsonBuild(t, map[string]string{"main.mk": jsonEscapedKeyMain}, nil, "--release")
	used := func(key string) int {
		r := runNative(t, exe, text(key))
		if r.code != 0 {
			t.Fatalf("exit %d\n%s\n%s", r.code, r.stdout, r.stderr)
		}
		var n int
		if _, err := fmt.Sscanf(r.stdout, "ok 0 %d", &n); err != nil {
			t.Fatalf("key %q: %q", key, r.stdout)
		}
		return n
	}
	plain, escaped := used("a"), used(`\u0061`)
	if escaped-plain > objects*perKey {
		t.Fatalf("escaped keys took %d bytes, plain keys %d: more than %d per object", escaped, plain, perKey)
	}
	t.Logf("plain %d bytes, escaped %d bytes for %d objects", plain, escaped, objects)
}

// jsonTaskDepthMain reads records like jsonDecodeMain's (k: duplicate keys
// refused, m: max_keys 3) and decodes each into One on a task with the
// default stack (StackSize.Default, 1 MiB), as a server's handler does,
// printing "ok", "depth <offset>" or "other".
const jsonTaskDepthMain = `import js = std.json

struct One {
    export id: u32
}

gen js.Codec(One)

Decode(h: &Heap, text: str, mode: str, out: mut int) {
    a := Arena.New(h) else {
        *out = -2
        return
    }
    defer a.Free()
    var o := js.DecodeOptions.Default()
    if mode == "k" {
        o.reject_duplicate_keys = true
    } else if mode == "m" {
        o.max_keys = 3
    }
    *out = match One.ParseJsonWith(&a, text, o) {
        ok(_) { -1 }
        err(js.Depth(offset)) { offset }
        err(_) { -2 }
    }
}

export Main(sys: &System): Utf8Error|ReadError|WriteError|ParseError|OutOfMemory!void {
    var inp := sys.Stdin()
    buf := try sys.arena.Slice[u8](1 << 20)
    n := try inp.ReadAll(buf)
    data := buf[0..n]
    var out := sys.Stdout()
    var i := 0
    for i < n {
        var j := i
        for data[j] != 0x0A {
            j += 1
        }
        head := try str.From(data[i..j])
        len := Cast[int](try head.ParseInt())
        mode := try str.From(data[j + 1..j + 2])
        text := try str.From(data[j + 2..j + 1 + len])
        i = j + 1 + len
        var r := -2
        scope s := sys.io.ScopeWith(Limits(tasks: 1, stack: StackSize.Default)) {
            s.go Decode(sys.heap, text, mode, mut r)
        }
        if r == -1 {
            try out.Str("ok\n")
        } else if r >= 0 {
            try Print(mut out, "depth {r}\n", (r: r))
        } else {
            try out.Str("other\n")
        }
    }
}
`

// TestSTDJSON_DecodeStrictDepthTask: while keys are checked a skip recurses
// once per level, so its depth limit must hold on the stack a server's
// handler runs on: on a default task stack (1 MiB), dev and release, 511
// levels of arrays or objects read and 512 are Depth at the 512th bracket,
// never a stack-limit panic. (Measured on x86-64 Windows, the strict skip
// takes about 1 KiB per level in a dev build and under 0.5 KiB in a release
// build; the default skip's stack is constant.)
func TestSTDJSON_DecodeStrictDepthTask(t *testing.T) {
	const base = `{"id":1,"x":`
	arrays := func(n int) string { return strings.Repeat("[", n) + strings.Repeat("]", n) }
	var inputs, wants []string
	for _, mode := range []string{"k", "m"} {
		inputs = append(inputs,
			mode+base+arrays(511)+`}`,
			mode+base+arrays(512)+`}`,
			mode+base+jsonNestObjects(511)+`}`,
			mode+base+jsonNestObjects(512)+`}`)
		wants = append(wants,
			"ok",
			fmt.Sprintf("depth %d", len(base)+511),
			"ok",
			fmt.Sprintf("depth %d", len(base)+511*len(`{"k":`)))
	}
	for _, build := range []string{"dev", "release"} {
		t.Run(build, func(t *testing.T) {
			var flags []string
			if build == "release" {
				flags = []string{"--release"}
			}
			exe := jsonBuild(t, map[string]string{"main.mk": jsonTaskDepthMain}, nil, flags...)
			r := runNative(t, exe, jsonRecords(inputs))
			if r.code != 0 {
				t.Fatalf("exit %d\n%s\n%s", r.code, r.stdout, r.stderr)
			}
			got := strings.Split(strings.TrimSuffix(strings.ReplaceAll(r.stdout, "\r\n", "\n"), "\n"), "\n")
			if len(got) != len(wants) {
				t.Fatalf("%d lines for %d cases:\n%s", len(got), len(wants), r.stdout)
			}
			for k := range wants {
				if got[k] != wants[k] {
					t.Errorf("case %d (%s, %d bytes): got %s, want %s", k, inputs[k][:1], len(inputs[k]), got[k], wants[k])
				}
			}
		})
	}
}
